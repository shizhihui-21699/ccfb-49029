require_relative 'cure_model'

module Lacquer
  # 一次排程中某道漆层的计算结果
  class LayerPlan
    attr_reader :layer, :boundaries, :start_at, :gate_stage, :gate_at,
                :coat_end_at, :warnings, :now

    def initialize(layer:, boundaries:, start_at:, gate_stage:, gate_at:,
                   coat_end_at:, now:, warnings: [])
      @layer = layer
      @boundaries = boundaries
      @start_at = start_at
      @gate_stage = gate_stage
      @gate_at = gate_at
      @coat_end_at = coat_end_at
      @now = now
      @warnings = warnings
    end

    def gate_time(stage)
      stage.to_sym == :tack_free ? @boundaries.tack_free_at : @boundaries.hard_at
    end

    def stage_now
      @boundaries.stage_at(@now)
    end

    def gate_reached?
      @gate_at.nil? || @now >= @gate_at
    end

    def bottleneck_hours
      h = @boundaries.total_hard_hours
      h.nil? ? Float::INFINITY : h
    end

    def to_h
      @layer.to_h.merge(
        'schedule_start' => TimeUtil.iso(@start_at),
        'coat_end_at' => TimeUtil.iso(@coat_end_at),
        'coat_gate_stage' => @gate_stage,
        'gate_at' => TimeUtil.iso(@gate_at),
        'gate_reached' => gate_reached?,
        'stage_now' => stage_now,
        'boundaries' => @boundaries.to_h,
        'plan_warnings' => @warnings
      )
    end
  end

  # 一次排程中某道工序的计算结果
  class OpPlan
    attr_reader :op, :earliest_start, :scheduled_start, :scheduled_end, :ready_at,
                :window_start, :window_end, :window_layer_id, :feasible, :missed,
                :closing_soon, :status_now, :reasons, :warnings, :now

    def initialize(op:, now:, earliest_start: nil, scheduled_start: nil,
                   scheduled_end: nil, ready_at: nil, window_start: nil,
                   window_end: nil, window_layer_id: nil, feasible: true,
                   missed: false, closing_soon: false, status_now: 'scheduled',
                   reasons: [], warnings: [])
      @op = op
      @now = now
      @earliest_start = earliest_start
      @scheduled_start = scheduled_start
      @scheduled_end = scheduled_end
      @ready_at = ready_at
      @window_start = window_start
      @window_end = window_end
      @window_layer_id = window_layer_id
      @feasible = feasible
      @missed = missed
      @closing_soon = closing_soon
      @status_now = status_now
      @reasons = reasons
      @warnings = warnings
    end

    def window_hours
      TimeUtil.hours(@window_start, @window_end)
    end

    def to_h
      @op.to_h.merge(
        'earliest_start' => TimeUtil.iso(@earliest_start),
        'scheduled_start' => TimeUtil.iso(@scheduled_start),
        'scheduled_end' => TimeUtil.iso(@scheduled_end),
        'ready_at' => TimeUtil.iso(@ready_at),
        'window_start' => TimeUtil.iso(@window_start),
        'window_end' => TimeUtil.iso(@window_end),
        'window_hours' => window_hours&.round(2),
        'feasible' => @feasible,
        'window_missed' => @missed,
        'closing_soon' => @closing_soon,
        'status_now' => @status_now,
        'reasons' => @reasons,
        'plan_warnings' => @warnings
      )
    end
  end

  # 一个器物的完整排程结果
  class Plan
    attr_reader :order, :artifact, :now, :model, :layer_plans, :op_plans,
                :warnings, :bottleneck_layer_plan, :critical_ready_at,
                :planned_finish_at, :generated_at

    def initialize(order:, artifact:, now:, model:, layer_plans:, op_plans:,
                   warnings:, bottleneck_layer_plan:, critical_ready_at:,
                   planned_finish_at:, generated_at: Time.now)
      @order = order
      @artifact = artifact
      @now = now
      @model = model
      @layer_plans = layer_plans
      @op_plans = op_plans
      @warnings = warnings
      @bottleneck_layer_plan = bottleneck_layer_plan
      @critical_ready_at = critical_ready_at
      @planned_finish_at = planned_finish_at
      @generated_at = generated_at
    end

    def layer_plan(id)
      @layer_plans.find { |lp| lp.layer.id == id }
    end

    def op_plan(id)
      @op_plans.find { |op| op.op.id == id }
    end

    def to_h
      {
        generated_at: TimeUtil.iso(@generated_at),
        now: TimeUtil.iso(@now),
        order_id: @order&.id,
        artifact_id: @artifact.id,
        artifact_name: @artifact.name,
        model: @model.to_h,
        layers: @layer_plans.map(&:to_h),
        operations: @op_plans.map(&:to_h),
        bottleneck_layer_id: @bottleneck_layer_plan&.layer&.id,
        bottleneck_summary: bottleneck_summary,
        critical_ready_at: TimeUtil.iso(@critical_ready_at),
        planned_finish_at: TimeUtil.iso(@planned_finish_at),
        warnings: @warnings
      }
    end

    def bottleneck_summary
      lp = @bottleneck_layer_plan
      return nil unless lp
      l = lp.layer
      hard = lp.boundaries.total_hard_hours
      "最慢层：第#{l.position}道《#{l.name}》（#{l.thickness_um.to_i}μm），" \
        "当前温湿度下完全干固约需 #{TimeUtil.cn_duration(hard)}，整器进度按它走"
    end
  end

  # 排程过程中的可变上下文（不动持久化对象）
  class ScheduleContext
    attr_reader :now, :layer_plans, :op_plans, :activity_ends

    def initialize(now)
      @now = now
      @layer_plans = {}
      @op_plans = {}
      @activity_ends = {}
    end

    def signature
      [
        @layer_plans.keys.sort.map { |k| [k, @layer_plans[k].start_at.to_i, @layer_plans[k].gate_at&.to_i] },
        @op_plans.keys.sort.map { |k| [k, @op_plans[k].scheduled_start&.to_i, @op_plans[k].scheduled_end&.to_i] }
      ].hash
    end
  end

  # 工序排程器：
  #  1. 漆层按位置顺序串接，后一道的最早上漆时间 = 前一道达到 coat_gate（默认完全硬）；
  #  2. 每层用 CureEngine 按实测温湿度累积 + 当前条件延续投影出表干/全干时刻；
  #  3. 描金/螺钿卡在 [不粘手, 完全硬] 窗口；打磨/推光等全干门槛工序取相关层最晚硬时刻；
  #  4. 工序间 after_op_ids 依赖（如返工先磨后补）一并约束；
  #  5. 多轮迭代让“层等待工序完成、工序又依赖层边界”的环式约束收敛。
  class Planner
    def initialize(model: CureModel.new)
      @model = model
      @engine = CureEngine.new(model)
    end

    attr_reader :model, :engine

    def plan_order(order, now: Time.now, readings: [], forecast: nil)
      order.artifacts.map { |a| plan_artifact(a, order, now: now, readings: readings, forecast: forecast) }
    end

    def plan_artifact(artifact, order = nil, now: Time.now, readings: [], forecast: nil)
      forecast ||= ClimateProfile.from_readings(readings)
      ctx = ScheduleContext.new(now)

      previous_sig = nil
      6.times do
        schedule_layers(artifact, now, readings, forecast, ctx)
        schedule_operations(artifact, now, ctx)
        sig = ctx.signature
        break if sig == previous_sig
        previous_sig = sig
      end

      build_plan(artifact, order, now, ctx)
    end

    private

    def schedule_layers(artifact, now, readings, forecast, ctx)
      layers = artifact.layers.sort_by { |l| [l.position, l.id.to_s] }
      layers.each_with_index do |layer, idx|
        start = if layer.applied?
                  layer.applied_at
                else
                  candidates = [now]
                  # 注意：idx=0 时不能用 layers[idx - 1]，Ruby 负索引会绕回末层
                  prev = idx.zero? ? nil : layers[idx - 1]
                  if prev && ctx.layer_plans.key?(prev.id)
                    candidates << ctx.layer_plans[prev.id].gate_at
                  end
                  Array(layer.after_op_ids).each do |oid|
                    end_t = ctx.activity_ends["op:#{oid}"] || ctx.op_plans[oid]&.scheduled_end
                    candidates << end_t if end_t
                  end
                  candidates.compact.max
                end

        climate = if layer.applied? || (layer.temp_c && layer.rh)
                    nil # 已上漆用记录气候；计划层若显式给了气候假设也用它
                  else
                    forecast.conditions_at(start)
                  end
        boundaries = @engine.boundaries_for_layer(
          layer, readings, now, forecast: forecast, start_at: start, climate: climate
        )

        gate_stage = (layer.coat_gate || 'hard').to_sym
        gate_at = gate_stage == :tack_free ? boundaries.tack_free_at : boundaries.hard_at
        coat_end = start + (layer.coat_labor_hours || 1.5) * 3600.0

        warnings = []
        if boundaries.stalled
          warnings << "第#{layer.position}道《#{layer.name}》气候因子接近停滞（湿度过低？），干固时间可能大幅延长"
        end

        lp = LayerPlan.new(
          layer: layer, boundaries: boundaries, start_at: start,
          gate_stage: gate_stage.to_s, gate_at: gate_at, coat_end_at: coat_end,
          now: now, warnings: warnings
        )
        ctx.layer_plans[layer.id] = lp
        ctx.activity_ends["coat:#{layer.id}"] = coat_end
      end
    end

    def schedule_operations(artifact, now, ctx)
      artifact.operations.each do |op|
        if op.done?
          start = op.actual_start || op.scheduled_start
          end_t = op.actual_end || op.scheduled_end ||
                  (start && start + op.duration_hours * 3600.0)
          plan = build_op_plan(op, now, ctx, start: start, end_t: end_t, status_now: 'done')
          ctx.op_plans[op.id] = plan
          ctx.activity_ends["op:#{op.id}"] = end_t
          next
        end

        if op.in_progress? && op.actual_start
          start = op.actual_start
          end_t = op.actual_end || start + op.duration_hours * 3600.0
          plan = build_op_plan(op, now, ctx, start: start, end_t: end_t, status_now: 'in_progress')
          ctx.op_plans[op.id] = plan
          ctx.activity_ends["op:#{op.id}"] = end_t
          next
        end

        earliest = now
        Array(op.after_op_ids).each do |oid|
          dep_end = ctx.activity_ends["op:#{oid}"] || ctx.op_plans[oid]&.scheduled_end
          earliest = [earliest, dep_end].max if dep_end
        end

        window_start = window_end = nil
        window_layer_id = nil
        ready_at = nil
        feasible = true
        missed = false
        closing_soon = false
        reasons = []
        warnings = []
        status_now = 'scheduled'

        if op.window_op? || op.window_layer_id
          window_layer_id = op.window_layer_id || op.layer_id
          lp = ctx.layer_plans[window_layer_id]
          if lp
            window_start = lp.boundaries.tack_free_at
            window_end = lp.boundaries.hard_at
            earliest = [earliest, window_start].compact.max
            ready_at = window_start
            start = earliest
            end_t = start + op.duration_hours * 3600.0

            if window_end
              if start > window_end
                missed = true
                feasible = false
                status_now = 'window_closed'
                reasons << "窗口已关闭：漆面已于 #{TimeUtil.cn_time(window_end)} 完全硬，" \
                           "而工序最早 #{TimeUtil.cn_time(start)} 才能开始"
                warnings << "window_missed"
              elsif end_t > window_end
                feasible = false
                status_now = 'window_open' if now >= window_start
                reasons << "工时 #{TimeUtil.cn_duration(op.duration_hours)} 超过窗口剩余/全长，" \
                           "可能在漆面硬化前做不完"
                warnings << "window_too_short"
              else
                stage = lp.boundaries.stage_at(now)
                status_now = case stage
                             when :before_tack then 'waiting_window'
                             when :open then 'window_open'
                             else 'window_closed'
                             end
                closing_soon = lp.boundaries.closing_soon?(now)
                if stage == :before_tack
                  reasons << "等待《#{lp.layer.name}》表干：预计 #{TimeUtil.cn_time(window_start)} 不粘手"
                elsif stage == :open
                  remain = TimeUtil.hours(now, window_end)
                  reasons << "窗口开放中，距完全硬还剩约 #{TimeUtil.cn_duration(remain)}"
                  reasons << '窗口临近关闭，请立即安排' if closing_soon
                end
              end
            end
          else
            start = earliest
            end_t = start + op.duration_hours * 3600.0
          end
        elsif op.all_layers || op.stage_layer_id || op.layer_id
          stage = (op.requires_stage || 'hard').to_sym
          lids = if op.all_layers
                   artifact.layers.map(&:id)
                 else
                   [op.stage_layer_id || op.layer_id]
                 end
          gate_times = lids.map { |lid| ctx.layer_plans[lid]&.gate_time(stage) }.compact
          ready_at = gate_times.max
          earliest = [earliest, ready_at].compact.max
          start = earliest
          end_t = start + op.duration_hours * 3600.0
          if ready_at
            status_now = now >= ready_at ? 'ready' : 'waiting_cure'
            label = STAGE_LABELS[stage.to_s] || stage
            reasons << if now >= ready_at
                         "相关漆层已达到「#{label}」门槛，可以#{OP_KINDS[op.kind] || op.title}"
                       else
                         "等待漆层达到「#{label}」：最早 #{TimeUtil.cn_time(ready_at)}"
                       end
          end
        else
          start = earliest
          end_t = start + op.duration_hours * 3600.0
          status_now = now >= start ? 'ready' : 'scheduled'
        end

        plan = OpPlan.new(
          op: op, now: now, earliest_start: earliest, scheduled_start: start,
          scheduled_end: end_t, ready_at: ready_at, window_start: window_start,
          window_end: window_end, window_layer_id: window_layer_id,
          feasible: feasible, missed: missed, closing_soon: closing_soon,
          status_now: status_now, reasons: reasons, warnings: warnings
        )
        ctx.op_plans[op.id] = plan
        ctx.activity_ends["op:#{op.id}"] = end_t
      end
    end

    def build_op_plan(op, now, ctx, start:, end_t:, status_now:)
      window_start = window_end = nil
      window_layer_id = nil
      closing_soon = false
      if op.window_op? || op.window_layer_id
        window_layer_id = op.window_layer_id || op.layer_id
        lp = ctx.layer_plans[window_layer_id]
        if lp
          window_start = lp.boundaries.tack_free_at
          window_end = lp.boundaries.hard_at
          closing_soon = lp.boundaries.closing_soon?(now) && status_now == 'in_progress'
        end
      end
      OpPlan.new(
        op: op, now: now, earliest_start: op.scheduled_start,
        scheduled_start: start, scheduled_end: end_t,
        ready_at: op.window_op? ? window_start : op.scheduled_start,
        window_start: window_start, window_end: window_end,
        window_layer_id: window_layer_id, closing_soon: closing_soon,
        status_now: status_now
      )
    end

    def build_plan(artifact, order, now, ctx)
      layer_plans = artifact.layers.sort_by { |l| [l.position, l.id.to_s] }
                            .map { |l| ctx.layer_plans[l.id] }.compact
      op_plans = artifact.operations.map { |o| ctx.op_plans[o.id] }.compact

      warnings = []

      # 起皱风险：相邻两层，后一道实际上漆早于前一道的安全干固门槛
      sorted_layers = artifact.layers.sort_by { |l| [l.position, l.id.to_s] }
      sorted_layers.each_cons(2) do |prev_layer, next_layer|
        prev_lp = ctx.layer_plans[prev_layer.id]
        next if prev_lp.nil?
        gate = prev_lp.gate_at
        if next_layer.applied? && gate && next_layer.applied_at < gate
          warnings << {
            'code' => 'wrinkle_risk',
            'severity' => 'high',
            'message' => "起皱风险：第#{next_layer.position}道《#{next_layer.name}》在 " \
                         "#{TimeUtil.cn_time(next_layer.applied_at)} 上漆，早于第#{prev_layer.position}道" \
                         "《#{prev_layer.name}》达到「#{STAGE_LABELS[prev_lp.gate_stage] || prev_lp.gate_stage}」" \
                         "的时刻 #{TimeUtil.cn_time(gate)}"
          }
        end
      end

      op_plans.each do |op|
        op.warnings.each do |code|
          warnings << { 'code' => code, 'severity' => 'high',
                        'message' => "#{op.op.title}：#{op.reasons.first}" }
        end
      end
      layer_plans.each do |lp|
        lp.warnings.each do |msg|
          warnings << { 'code' => 'cure_stalled', 'severity' => 'medium', 'message' => msg }
        end
      end

      bottleneck = layer_plans.max_by(&:bottleneck_hours)

      # 整器所有漆层完全硬的时刻——终打磨/推光必须等它（“按最慢那层走”）
      critical_ready = layer_plans.map { |lp| lp.boundaries.hard_at }.compact.max

      finish_times = op_plans.map { |op| op.scheduled_end }.compact
      planned_finish = finish_times.max || critical_ready

      if order&.due_at && planned_finish && planned_finish > order.due_at
        warnings << {
          'code' => 'deadline_risk', 'severity' => 'medium',
          'message' => "按当前温湿度与工序安排，预计 #{TimeUtil.cn_time(planned_finish)} 完工，" \
                       "晚于交期 #{TimeUtil.cn_time(order.due_at)}（约 #{TimeUtil.cn_duration(TimeUtil.hours(order.due_at, planned_finish))}），" \
                       '可考虑调整荫房温湿度或与客户协商'
        }
      end

      Plan.new(
        order: order, artifact: artifact, now: now, model: @model,
        layer_plans: layer_plans, op_plans: op_plans, warnings: warnings,
        bottleneck_layer_plan: bottleneck, critical_ready_at: critical_ready,
        planned_finish_at: planned_finish
      )
    end
  end
end
