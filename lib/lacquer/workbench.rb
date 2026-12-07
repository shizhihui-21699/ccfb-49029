require_relative 'planner'

module Lacquer
  # 作坊当班工作台：把所有在制订单的排程结果压缩成“此刻需要人动手”的清单。
  class Workbench
    def initialize(store, planner: Planner.new)
      @store = store
      @planner = planner
    end

    def build(now: Time.now)
      result = {
        generated_at: TimeUtil.iso(now),
        open_windows: [],
        closing_soon: [],
        missed_windows: [],
        ready_actions: [],
        pending_decisions: [],
        active_remediations: [],
        open_defects: [],
        summary: {}
      }

      @store.orders.each do |order|
        next if %w[done cancelled].include?(order.status)

        plans = @planner.plan_order(order, now: now, readings: @store.readings)
        plans.each do |plan|
          collect_window_items(result, order, plan, now)
          collect_ready_actions(result, order, plan, now)
        end

        order.decisions.each do |d|
          next unless d.pending?
          result[:pending_decisions] << decision_item(order, d)
        end

        order.remediations.each do |r|
          next unless r.status == 'active'
          result[:active_remediations] << r.to_h.merge('order_no' => order.order_no, 'customer' => order.customer,
                                                       'order_title' => order.title)
        end

        order.defects.each do |d|
          next unless d.status == 'open'
          result[:open_defects] << d.to_h.merge('order_no' => order.order_no, 'customer' => order.customer)
        end
      end

      result[:summary] = {
        open_window_count: result[:open_windows].size,
        closing_soon_count: result[:closing_soon].size,
        missed_window_count: result[:missed_windows].size,
        ready_action_count: result[:ready_actions].size,
        pending_decision_count: result[:pending_decisions].size,
        active_remediation_count: result[:active_remediations].size,
        open_defect_count: result[:open_defects].size
      }
      result
    end

    private

    def base_item(order, plan, op_plan)
      op = op_plan.op
      lp = op_plan.window_layer_id ? plan.layer_plan(op_plan.window_layer_id) : nil
      {
        order_id: order.id,
        order_no: order.order_no,
        customer: order.customer,
        order_title: order.title,
        artifact_id: plan.artifact.id,
        artifact_name: plan.artifact.name,
        operation_id: op.id,
        kind: op.kind,
        kind_label: OP_KINDS[op.kind] || op.kind,
        title: op.title,
        assignee: op.assignee,
        target_layer_id: lp&.layer&.id,
        target_layer_name: lp&.layer&.name,
        window_start: TimeUtil.iso(op_plan.window_start),
        window_end: TimeUtil.iso(op_plan.window_end),
        window_end_cn: TimeUtil.cn_time(op_plan.window_end),
        window_hours: op_plan.window_hours&.round(2),
        duration_hours: op.duration_hours,
        reasons: op_plan.reasons,
        feasible: op_plan.feasible
      }
    end

    def collect_window_items(result, order, plan, now)
      plan.op_plans.each do |op_plan|
        op = op_plan.op
        next if op.done? || op.in_progress?
        next unless op.window_op? && op_plan.window_start && op_plan.window_end

        item = base_item(order, plan, op_plan)
        remain = TimeUtil.hours(now, op_plan.window_end)
        item[:remaining_hours] = remain&.round(2)
        item[:remaining_cn] = TimeUtil.cn_duration(remain)

        stage = plan.layer_plan(op_plan.window_layer_id)&.boundaries&.stage_at(now)
        if now >= op_plan.window_end
          rem_id = op.meta['remediation_id']
          rem_active = rem_id && order.remediations.any? { |r| r.id == rem_id && r.status == 'active' }
          unless rem_active
            item[:overdue_hours] = TimeUtil.hours(op_plan.window_end, now)&.round(2)
            item[:overdue_cn] = TimeUtil.cn_duration(TimeUtil.hours(op_plan.window_end, now))
            result[:missed_windows] << item
          end
        elsif stage == :open || now >= op_plan.window_start
          result[:open_windows] << item
          result[:closing_soon] << item if op_plan.closing_soon
        end
      end

      # 已在进行中的窗口工序也提示临近关闭
      plan.op_plans.each do |op_plan|
        op = op_plan.op
        next unless op.in_progress? && op.window_op? && op_plan.window_end && now < op_plan.window_end
        if op_plan.closing_soon
          item = base_item(order, plan, op_plan)
          item[:remaining_hours] = TimeUtil.hours(now, op_plan.window_end)&.round(2)
          item[:remaining_cn] = TimeUtil.cn_duration(TimeUtil.hours(now, op_plan.window_end))
          item[:in_progress] = true
          result[:closing_soon] << item
        end
      end
    end

    def collect_ready_actions(result, order, plan, now)
      # 1) 漆层门槛已到、下一道漆还没上 → 可以涂下一层
      sorted = plan.layer_plans.sort_by { |lp| [lp.layer.position, lp.layer.id.to_s] }
      sorted.each_with_index do |lp, idx|
        next unless lp.gate_at && now >= lp.gate_at
        next_layer = sorted[idx + 1]&.layer
        next if next_layer && next_layer.applied?
        # 下一道若还挂着未完成的前置工序（如返工先磨后补），它的计划起点在未来，
        # 此时真正“可开工”的是前置工序，不在此重复提示涂下一层。
        if next_layer
          next_lp = plan.layer_plan(next_layer.id)
          next if next_lp&.start_at && next_lp.start_at > now + 1
        end
        result[:ready_actions] << {
          type: 'coat_next',
          order_id: order.id, order_no: order.order_no, customer: order.customer,
          order_title: order.title, artifact_id: plan.artifact.id, artifact_name: plan.artifact.name,
          layer_id: lp.layer.id, layer_name: lp.layer.name,
          next_layer_id: next_layer&.id, next_layer_name: next_layer&.name,
          message: next_layer ?
            "《#{lp.layer.name}》已达「#{STAGE_LABELS[lp.gate_stage]}」，可以髹涂下一道《#{next_layer.name}》" :
            "《#{lp.layer.name}》已达「#{STAGE_LABELS[lp.gate_stage]}」，可安排后续工序",
          ready_at: TimeUtil.iso(lp.gate_at)
        }
      end

      # 2) 打磨/推光等门槛工序已就绪
      plan.op_plans.each do |op_plan|
        op = op_plan.op
        next if op.done? || op.in_progress?
        next if op.window_op?
        if op_plan.ready_at && now >= op_plan.ready_at
          result[:ready_actions] << {
            type: op.kind,
            order_id: order.id, order_no: order.order_no, customer: order.customer,
            order_title: order.title, artifact_id: plan.artifact.id, artifact_name: plan.artifact.name,
            operation_id: op.id, kind: op.kind, kind_label: OP_KINDS[op.kind] || op.kind,
            title: op.title, message: op_plan.reasons.first || "#{op.title} 已可开工",
            ready_at: TimeUtil.iso(op_plan.ready_at)
          }
        end
      end
    end

    def decision_item(order, d)
      {
        decision_id: d.id, order_id: order.id, order_no: order.order_no,
        customer: order.customer, order_title: order.title,
        change_id: d.change_id, question: d.question, created_at: TimeUtil.iso(d.created_at),
        options: d.options.map(&:to_h)
      }
    end
  end
end
