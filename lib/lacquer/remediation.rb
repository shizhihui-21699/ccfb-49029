require_relative 'planner'

module Lacquer
  # 描金/螺钿窗口错过（漆面已完全硬）后的返工编排：
  #   1) 打磨磨掉这道失效漆面（grind，硬干门槛已满足）；
  #   2) 补髹一道同厚度新漆层（等待关系挂在磨除工序之后）；
  #   3) 在新层的 [不粘手, 完全硬] 窗口重做描金/螺钿；
  #   4) 排程器自动把终打磨/推光等全层工序后移，并算出新增工期。
  class RemediationService
    STRIP_GRIND_HOURS = 3.0

    def initialize(store, planner: Planner.new)
      @store = store
      @planner = planner
    end

    def create_for_missed_window(order_id, operation_id, now: Time.now, reason: 'window_closed')
      order = @store.find_order!(order_id)
      op = order.find_operation(operation_id)
      raise ValidationError, "工序不存在: #{operation_id}" if op.nil?
      raise ValidationError, "工序 #{op.id} 不是描金/螺钿窗口工序" unless op.window_op?

      artifact = order.artifacts.find { |a| a.operation(op.id) }
      raise ValidationError, '找不到工序所属器物' if artifact.nil?

      target_layer = artifact.layer(op.window_layer_id || op.layer_id)

      remediation = Remediation.new(
        id: @store.new_id('REM'), order_id: order.id, artifact_id: artifact.id,
        reason: reason, operation_id: op.id, layer_id: target_layer&.id,
        created_at: now, status: 'active'
      )

      # 第一步：磨除已错过窗口的漆面
      strip = Operation.new(
        id: @store.new_id('OP'),
        kind: 'grind',
        title: "磨除失效漆面：#{target_layer ? target_layer.name : op.title}",
        layer_id: target_layer&.id,
        stage_layer_id: target_layer&.id,
        requires_stage: 'hard',
        duration_hours: STRIP_GRIND_HOURS,
        status: 'pending',
        remediation_id: remediation.id,
        meta: { 'purpose' => 'strip_failed_coat', 'target_layer_id' => target_layer&.id }
      )
      artifact.operations << strip

      # 第二步：补髹重做层（厚度/漆种与原层一致），必须等磨除完成
      new_layer = Layer.new(
        id: @store.new_id('LYR'),
        position: artifact.layers.map(&:position).max + 1,
        name: "补髹重做层（返工替换：#{target_layer ? target_layer.name : '原漆面'}）",
        lacquer: target_layer&.lacquer || '天然大漆',
        thickness_um: target_layer&.thickness_um || 60.0,
        zone: target_layer&.zone || 'yinfang',
        coat_gate: 'hard',
        replaces_layer_id: target_layer&.id,
        after_op_ids: [strip.id],
        note: "窗口错过返工：先磨除 #{strip.id}，再补髹；#{reason}"
      )
      artifact.layers << new_layer

      # 第三步：在新窗口重做装饰工序
      redo_op = Operation.new(
        id: @store.new_id('OP'),
        kind: op.kind,
        title: "重做#{OP_KINDS[op.kind] || op.title}（新窗口）",
        window_layer_id: new_layer.id,
        duration_hours: op.duration_hours,
        after_op_ids: [strip.id],
        remediation_id: remediation.id,
        note: "替代原工序 #{op.id}；原窗口已于漆面全干后关闭"
      )
      artifact.operations << redo_op

      op.meta['remediation_id'] = remediation.id
      op.meta['remediation_note'] = '窗口错过，已生成返工方案'

      # 用排程器测算返工后的完成时刻与延误
      plan = @planner.plan_artifact(artifact, order, now: now, readings: @store.readings)
      redo_plan = plan.op_plan(redo_op.id)
      redo_finish = redo_plan&.scheduled_end
      remediation.delay_hours = redo_finish ? TimeUtil.hours(now, redo_finish) : nil
      tack_at = redo_plan&.window_start
      remediation.summary =
        "返工步骤：磨除旧漆约#{STRIP_GRIND_HOURS.to_i}小时 → 补髹#{new_layer.thickness_um.to_i}μm并按当前温湿度干固" \
        "（预计 #{TimeUtil.cn_time(tack_at)} 进入不粘手窗口）→ 重做#{OP_KINDS[op.kind]}约#{op.duration_hours.round(1)}小时。" \
        "自此刻到重做完成约需 #{TimeUtil.cn_duration(remediation.delay_hours)}。"

      order.remediations << remediation
      @store.save!
      { remediation: remediation, plan: plan, redo_operation: redo_op,
        strip_operation: strip, new_layer: new_layer }
    end

    def complete(remediation_id, now: Time.now)
      order = @store.orders.find { |o| o.remediations.any? { |r| r.id == remediation_id } }
      raise ValidationError, "返工单不存在: #{remediation_id}" if order.nil?
      rem = order.remediations.find { |r| r.id == remediation_id }
      rem.status = 'done'
      rem.summary = "#{rem.summary}（已于 #{TimeUtil.cn_time(now)} 完成）"
      @store.save!
      rem
    end
  end
end
