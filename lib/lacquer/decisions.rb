require_relative 'planner'

module Lacquer
  # 螺钿图案复杂度 → 镶嵌工时的透明估算（作坊可按实际工效调整常量）
  module PatternEstimate
    DETAIL_BONUS_HOURS = { 'simple' => 0.0, 'complex' => 4.0, 'intricate' => 12.0 }.freeze
    BASE_HOURS = 3.0          # 起稿、取材、排版
    PER_PIECE_HOURS = 0.25    # 每片螺钿裁切/嵌入
    PER_CM2_HOURS = 0.05      # 图案面积工时
    SUPPLEMENT_THICKNESS_UM = 60.0 # 追加干固轮次时补髹层厚度

    module_function

    def inlay_hours(pieces:, area_cm2:, detail: 'complex')
      detail_key = detail.to_s
      bonus = DETAIL_BONUS_HOURS.key?(detail_key) ? DETAIL_BONUS_HOURS[detail_key] : DETAIL_BONUS_HOURS['complex']
      BASE_HOURS + pieces.to_i * PER_PIECE_HOURS + area_cm2.to_f * PER_CM2_HOURS + bonus
    end
  end

  class DecisionService
    def initialize(store, planner: Planner.new)
      @store = store
      @planner = planner
    end

    # 客户追加/加复杂螺钿图案：登记变更，生成一份带量化选项的师傅裁定单
    def create_pattern_change(order_id, attrs = {}, now: Time.now)
      order = @store.find_order!(order_id)
      artifact = attrs['artifact_id'] ? order.artifact(attrs['artifact_id']) : order.artifacts.first
      raise ValidationError, '订单下没有器物' if artifact.nil?

      pattern = {
        'desc' => attrs['pattern_desc'] || attrs[:pattern_desc] || '追加螺钿图案',
        'pieces' => (attrs['pieces'] || attrs[:pieces] || 18).to_i,
        'area_cm2' => (attrs['area_cm2'] || attrs[:area_cm2] || 120).to_f,
        'detail' => attrs['detail'] || attrs[:detail] || 'complex'
      }

      change = ChangeRequest.new(
        id: @store.new_id('CHG'), order_id: order.id, artifact_id: artifact.id,
        kind: 'pearl_expansion',
        title: "客户追加螺钿图案：#{pattern['desc']}（#{pattern['pieces']}片/#{pattern['area_cm2'].to_i}cm²/#{pattern['detail']}）",
        pattern: pattern, created_at: now, status: 'open'
      )
      order.changes << change

      # 找到原定的螺钿工序；没有就补一道，挂在最末一道漆层的窗口上
      pearl_op = artifact.operations.find { |o| o.kind == 'pearl' && !o.done? }
      bed_layer = if pearl_op && (pearl_op.window_layer_id || pearl_op.layer_id)
                    artifact.layer(pearl_op.window_layer_id || pearl_op.layer_id)
                  end
      bed_layer ||= artifact.layers.max_by(&:position)
      if pearl_op.nil?
        pearl_op = Operation.new(
          id: @store.new_id('OP'), kind: 'pearl', title: '螺钿镶嵌（原定图案）',
          window_layer_id: bed_layer.id, duration_hours: 8.0
        )
        artifact.operations << pearl_op
      end

      plan = @planner.plan_artifact(artifact, order, now: now, readings: @store.readings)
      op_plan = plan.op_plan(pearl_op.id)
      window_hours = op_plan&.window_hours
      window_start = op_plan&.window_start
      window_end = op_plan&.window_end

      # 当下还在窗口内时，真正能用来赶工的是“剩余时长”；窗口未开则用全长预估
      window_remaining =
        if window_end && window_start && now >= window_start && now < window_end
          TimeUtil.hours(now, window_end)
        elsif window_end && now >= window_end
          0.0
        else
          window_hours
        end
      capacity_hours = window_remaining || window_hours

      work_hours = PatternEstimate.inlay_hours(
        pieces: pattern['pieces'], area_cm2: pattern['area_cm2'], detail: pattern['detail']
      )

      # 追加一轮补髹的干固工时：按目标漆层所在区域最近气候推算
      profile = ClimateProfile.from_readings(@store.readings, zone: bed_layer.zone)
      t, rh = profile.conditions_at(now)
      k = @planner.model.climate_speed(t, rh)
      supp_th = PatternEstimate::SUPPLEMENT_THICKNESS_UM
      supp_tack_h = @planner.model.required_hours(:tack_free, supp_th) / k
      supp_hard_h = @planner.model.required_hours(:hard, supp_th) / k
      extra_cure_hours = supp_hard_h
      extra_delay_hours = supp_hard_h + 1.5 # 含补髹人工

      proceed_fit = capacity_hours && work_hours <= capacity_hours * 0.9
      options = [
        DecisionOption.new(
          key: 'proceed',
          label: '不新增干固轮次，在当前漆面窗口内赶做',
          description: '沿用原定工序与窗口，把追加图案并入本轮螺钿；服务按图案复杂度估算工时并与窗口可用时长比对。',
          impact: {
            'work_hours' => work_hours.round(1),
            'window_total_hours' => window_hours&.round(1),
            'window_remaining_hours' => window_remaining&.round(1),
            'capacity_hours' => capacity_hours&.round(1),
            'window_opened_at' => TimeUtil.iso(window_start),
            'window_closes_at' => TimeUtil.iso(window_end),
            'fits_window' => proceed_fit == true,
            'extra_cure_hours' => 0.0,
            'delay_hours' => 0.0,
            'risk' => proceed_fit == false ?
              "估算追加镶嵌工时 #{work_hours.round(1)} 小时，窗口可用约 #{capacity_hours.round(1)} 小时，" \
              '复杂图案可能在漆面完全硬化前做不完；一旦窗口关闭只能磨漆重补、耽误数天' :
              '工时在窗口容量内，但仍需师傅现场按指触状态判断'
          }
        ),
        DecisionOption.new(
          key: 'add_cycle',
          label: '单独多等一轮干固期：追加补髹层，在新窗口分轮镶嵌（稳妥）',
          description: '新增一道 45μm 补髹漆，按当前温湿度重新累积干固；原窗口可先做首轮，新层窗口完成追加图案，' \
                      '终打磨/推光自动等齐所有漆层。',
          impact: {
            'work_hours' => work_hours.round(1),
            'supplement_thickness_um' => supp_th,
            'climate_temp_c' => t.round(1),
            'climate_rh' => rh.round(1),
            'climate_speed' => k.round(3),
            'extra_cure_hours' => extra_cure_hours.round(1),
            'new_window_hours' => (supp_hard_h - supp_tack_h).round(1),
            'delay_hours' => extra_delay_hours.round(1),
            'delay_cn' => TimeUtil.cn_duration(extra_delay_hours),
            'risk' => '工期增加约一个干固周期，但窗口充裕、起皱与错过窗口风险最低'
          }
        )
      ]

      decision = Decision.new(
        id: @store.new_id('DEC'), order_id: order.id, change_id: change.id,
        question: '客户追加的螺钿图案比原定工序复杂，要不要单独多等一轮干固期？请师傅裁定。',
        options: options, status: 'pending', created_at: now
      )
      order.decisions << decision
      change.decision_id = decision.id

      @store.save!
      decision
    end

    # 师傅裁定。服务记录决定并据此调整排程结构；不替师傅选择。
    def decide(decision_id, choice:, decider:, note: nil, now: Time.now)
      order, decision = @store.find_decision!(decision_id)
      raise ConflictError, '该裁定已经决定' unless decision.pending?
      option = decision.option(choice)
      raise ValidationError, "未知裁定选项: #{choice}" if option.nil?

      decision.status = 'decided'
      decision.choice = choice.to_s
      decision.decider = decider.to_s.empty? ? '师傅' : decider
      decision.note = note
      decision.decided_at = now

      change = order.changes.find { |c| c.id == decision.change_id }
      change&.tap { |c| c.status = 'decided' }

      artifact = change ? order.artifact(change.artifact_id) : order.artifacts.first
      if choice.to_s == 'add_cycle'
        apply_extra_cycle!(order, artifact, change, decision, now)
      else
        apply_proceed!(artifact, decision)
      end

      @store.save!
      { order: order, decision: decision }
    end

    private

    # 裁定“多等一轮”：追加补髹层 + 新窗口上的追加螺钿工序，后续全层打磨自动等齐
    def apply_extra_cycle!(order, artifact, change, decision, now)
      original_pearl = artifact.operations.find { |o| o.kind == 'pearl' }
      bed_layer = artifact.layer(original_pearl&.window_layer_id || original_pearl&.layer_id) ||
                  artifact.layers.max_by(&:position)

      profile = ClimateProfile.from_readings(@store.readings, zone: bed_layer.zone)
      t, rh = profile.conditions_at(now)

      new_layer = Layer.new(
        id: @store.new_id('LYR'),
        position: artifact.layers.map(&:position).max + 1,
        name: '追加补髹层（螺钿变更·额外干固轮次）',
        lacquer: bed_layer.lacquer,
        thickness_um: PatternEstimate::SUPPLEMENT_THICKNESS_UM,
        temp_c: t.round(1), rh: rh.round(1), zone: bed_layer.zone,
        coat_gate: 'hard',
        source_change_id: change&.id,
        note: "师傅 #{decision.decider} 裁定追加干固轮次；#{decision.note}"
      )
      artifact.layers << new_layer

      work_hours = decision.option('add_cycle')&.impact&.dig('work_hours')
      extra_op = Operation.new(
        id: @store.new_id('OP'),
        kind: 'pearl',
        title: '追加螺钿图案（新干固窗口分轮镶嵌）',
        window_layer_id: new_layer.id,
        duration_hours: work_hours || 12.0,
        after_op_ids: original_pearl ? [original_pearl.id] : [],
        change_id: change&.id,
        assignee: decision.decider,
        note: "依据裁定 #{decision.id} 增设"
      )
      artifact.operations << extra_op

      # 交期风险由排程器在下次规划时自动算出；这里留一条变更轨迹
      change&.tap do |c|
        c.note = [c.note, "裁定 add_cycle：新增 #{new_layer.id} 与 #{extra_op.id}"].compact.join('；')
      end
    end

    # 裁定“不额外加轮”：把追加工时并入原螺钿工序并记录师傅判断，排程器会继续报窗口可行性
    def apply_proceed!(artifact, decision)
      pearl_op = artifact.operations.find { |o| o.kind == 'pearl' && !o.done? }
      return unless pearl_op
      work_hours = decision.option('proceed')&.impact&.dig('work_hours')
      pearl_op.meta['change_decision'] = {
        'decision_id' => decision.id,
        'choice' => 'proceed',
        'decider' => decision.decider,
        'decided_at' => TimeUtil.iso(decision.decided_at),
        'expanded_work_hours' => work_hours
      }
      if work_hours && work_hours > pearl_op.duration_hours
        pearl_op.duration_hours = work_hours
      end
      pearl_op.note = [pearl_op.note, "师傅 #{decision.decider} 裁定按原窗口完成追加图案"].compact.join('；')
    end
  end
end
