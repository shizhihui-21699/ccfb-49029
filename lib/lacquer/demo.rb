require_relative 'store'
require_relative 'planner'
require_relative 'workbench'
require_relative 'decisions'
require_relative 'remediation'

module Lacquer
  # 内置演示场景：
  #   订单 A —— 平遥云锦阁的螺钿六扇屏风：漆层经历过阴冷干燥天气后回暖，
  #             最上面的螺钿地子此刻正处于“不粘手但未全硬”窗口；
  #   订单 B —— 太原博物院文创的螺钿笔筒：厚面漆在前期恶劣气候下干固慢，
  #             螺钿窗口刚刚关闭，需要走返工编排。
  # `bin/lacquer demo` 会把整条业务链路跑一遍并打印测算结果；
  # `bin/lacquer serve` 首次启动时用同一套数据播种台账。
  module Demo
    module_function

    CLIMATE_SERIES = [
      [96.0, 14.0, 52.0], [80.0, 14.5, 54.0], [72.0, 16.0, 58.0],
      [56.0, 17.5, 62.0], [48.0, 19.0, 66.0], [40.0, 20.0, 70.0],
      [24.0, 22.0, 74.0], [12.0, 24.0, 78.0], [10.0, 25.0, 80.0],
      [6.0, 26.0, 82.0], [2.0, 27.0, 84.0], [0.5, 26.0, 83.0]
    ].freeze

    def populate(store, now = Time.now)
      populate_climate(store, now)
      populate_order_a(store, now)
      populate_order_b(store, now)
      store
    end

    def build_store(now = Time.now)
      populate(Store.new(path: nil), now)
    end

    def populate_climate(store, now)
      CLIMATE_SERIES.each do |ago_h, temp, rh|
        store.add_reading(
          at: now - (ago_h * 3600).to_i, temp_c: temp, rh: rh,
          zone: 'yinfang', source: 'sensor'
        )
      end
    end

    def populate_order_a(store, now)
      order = Order.new(
        id: store.new_id('ORD'), order_no: 'ORD-2026-001',
        customer: '平遥古城·云锦阁', title: '推光黑漆螺钿六扇屏风',
        due_at: now + (18 * 24 * 3600), created_at: now - (6 * 24 * 3600),
        status: 'in_progress', note: '客户要求黑色推光地，螺钿花鸟图案'
      )
      store.add_order(order)
      art = Artifact.new(id: store.new_id('ART'), order_id: order.id, name: '黑漆螺钿六扇屏风')
      order.artifacts << art

      l1 = Layer.new(id: store.new_id('LYR'), position: 1, name: '第一道底漆（灰漆）',
                     lacquer: '精制大漆+瓦片灰', thickness_um: 90, temp_c: 25.0, rh: 80.0,
                     applied_at: now - (8 * 24 * 3600))
      l2 = Layer.new(id: store.new_id('LYR'), position: 2, name: '第二道中涂漆',
                     thickness_um: 65, temp_c: 25.0, rh: 80.0, applied_at: now - (6 * 24 * 3600))
      l3 = Layer.new(id: store.new_id('LYR'), position: 3, name: '推光面漆（螺钿地子）',
                     thickness_um: 45, temp_c: 25.0, rh: 80.0, applied_at: now - (10 * 3600))
      art.layers.concat([l1, l2, l3])

      pearl = Operation.new(id: store.new_id('OP'), kind: 'pearl',
                            title: '螺钿镶嵌（原定花鸟图案）', window_layer_id: l3.id,
                            duration_hours: 6.0, assignee: '李师傅')
      grind = Operation.new(id: store.new_id('OP'), kind: 'grind',
                             title: '打磨退光（水砂纸→木炭）', all_layers: true,
                             requires_stage: 'hard', duration_hours: 12.0, after_op_ids: [pearl.id])
      polish = Operation.new(id: store.new_id('OP'), kind: 'polish',
                              title: '推光（细砖灰+麻油手掌推光）', all_layers: true,
                              requires_stage: 'hard', duration_hours: 6.0, after_op_ids: [grind.id])
      art.operations.concat([pearl, grind, polish])
      order
    end

    def populate_order_b(store, now)
      order = Order.new(
        id: store.new_id('ORD'), order_no: 'ORD-2026-002',
        customer: '太原·晋商博物院文创部', title: '螺钿漆器笔筒（加急补单）',
        due_at: now + (5 * 24 * 3600), created_at: now - (9 * 24 * 3600),
        status: 'in_progress', note: '厚面漆客户指定要饱满反光，干得慢'
      )
      store.add_order(order)
      art = Artifact.new(id: store.new_id('ART'), order_id: order.id, name: '螺钿笔筒')
      order.artifacts << art

      b1 = Layer.new(id: store.new_id('LYR'), position: 1, name: '底漆',
                     thickness_um: 70, temp_c: 15.0, rh: 55.0, applied_at: now - (210 * 3600))
      b2 = Layer.new(id: store.new_id('LYR'), position: 2, name: '厚推光面漆（螺钿地子）',
                     thickness_um: 80, temp_c: 15.0, rh: 55.0, applied_at: now - (200 * 3600))
      art.layers.concat([b1, b2])

      pearl = Operation.new(id: store.new_id('OP'), kind: 'pearl',
                            title: '螺钿镶嵌（博物院纹样）', window_layer_id: b2.id,
                            duration_hours: 6.0, assignee: '张师傅')
      grind = Operation.new(id: store.new_id('OP'), kind: 'grind',
                            title: '打磨退光', all_layers: true, requires_stage: 'hard',
                            duration_hours: 8.0, after_op_ids: [pearl.id])
      art.operations.concat([pearl, grind])
      order
    end

    # 命令行演示：跑完整链路并打印报告；关键不变量不满足时抛错
    def run(io = $stdout, now: Time.now)
      io.puts '=' * 72
      io.puts '  推光漆器 · 髹涂工序管理服务 —— 场景演示'
      io.puts "  模拟当前时刻：#{TimeUtil.cn_time(now)}"
      io.puts '=' * 72

      store = build_store(now)
      planner = Planner.new
      workbench = Workbench.new(store, planner: planner)

      print_climate_sensitivity(io, planner)
      print_order_plans(io, store, planner, now)
      wb = workbench.build(now: now)
      print_workbench(io, wb)

      run_change_decision(io, store, now)
      run_remediation(io, store, now)
      run_wrinkle_self_check(io, now)

      io.puts "\n" + '=' * 72
      io.puts '  演示完成：干固累积排程 / 窗口管控 / 师傅裁定 / 返工编排 均已走通。'
      io.puts '  启动 HTTP 服务：ruby bin/lacquer serve  （默认 http://127.0.0.1:8080）'
      io.puts '=' * 72
      true
    end

    def print_climate_sensitivity(io, planner)
      io.puts "\n【1】温湿度对大漆干固速度的影响（60μm 标准层，到表干 4h / 全干 30h 基准）"
      io.puts '-' * 72
      rows = [
        ['理想荫房', 25.0, 80.0],
        ['回暖湿润', 27.0, 84.0],
        ['春秋常见', 20.0, 70.0],
        ['阴冷潮湿', 16.0, 58.0],
        ['干冷天气', 14.0, 52.0],
        ['过干（漆酶近停）', 12.0, 40.0]
      ]
      rows.each do |name, t, rh|
        k = planner.model.climate_speed(t, rh)
        tack = k > 1e-9 ? planner.model.tack_ref_hours / k : Float::INFINITY
        hard = k > 1e-9 ? planner.model.hard_ref_hours / k : Float::INFINITY
        slow = k > 1e-9 ? 1.0 / k : Float::INFINITY
        slow_cn = slow.infinite? ? '∞（近乎不干）' : format('%.1f', slow)
        io.puts format('  %-12s %4.0f℃ %3.0f%%  速度倍率 %5.2f  表干约 %-16s 全干约 %-18s 比理想慢 %s倍',
                       name, t, rh, k, TimeUtil.cn_duration(tack), TimeUtil.cn_duration(hard), slow_cn)
      end
    end

    def print_order_plans(io, store, planner, now)
      io.puts "\n【2】订单排程：每层按自己的厚度与温湿度经历独立累积，整器按最慢层走"
      store.orders.each do |order|
        plan = planner.plan_order(order, now: now, readings: store.readings).first
        io.puts "\n  ◆ #{order.order_no} #{order.customer} —— #{order.title}"
        io.puts "    交期：#{TimeUtil.cn_time(order.due_at)}"
        plan.layer_plans.each do |lp|
          b = lp.boundaries
          io.puts format('    - 第%d道《%s》%dμm | 上漆 %s | 表干 %s(%s) | 全干 %s(%s) | 窗口长 %s | 此刻进度 %.0f%%',
                         lp.layer.position, lp.layer.name, lp.layer.thickness_um.to_i,
                         TimeUtil.cn_time(lp.start_at),
                         TimeUtil.cn_time(b.tack_free_at), b.tack_source == 'master_check' ? '实测' : '模型',
                         TimeUtil.cn_time(b.hard_at), b.hard_source == 'master_check' ? '实测' : '模型',
                         TimeUtil.cn_duration(b.window_hours), (b.progress(:hard) * 100).round)
        end
        io.puts "    瓶颈：#{plan.bottleneck_summary}"
        plan.op_plans.each do |op|
          extra = op.window_end ? " 窗口[#{TimeUtil.cn_clock(op.window_start)}~#{TimeUtil.cn_clock(op.window_end)}] 状态=#{op.status_now}" : " 状态=#{op.status_now}"
          io.puts format('    · 工序《%s》%sh 计划 %s ~ %s%s%s',
                         op.op.title, op.op.duration_hours.to_i,
                         TimeUtil.cn_time(op.scheduled_start), TimeUtil.cn_time(op.scheduled_end),
                         extra, op.missed ? '  ⚠ 窗口已错过' : op.feasible ? '' : '  ⚠ 窗口时长不足')
          op.reasons.each { |r| io.puts "        ↳ #{r}" }
        end
        plan.warnings.each { |w| io.puts "    ⚠ [#{w['code']}] #{w['message']}" }
      end
    end

    def print_workbench(io, wb)
      io.puts "\n【3】当班工作台（此刻要动手的事）"
      io.puts '-' * 72
      s = wb[:summary]
      io.puts "  开放窗口 #{s[:open_window_count]} | 临近关闭 #{s[:closing_soon_count]} | " \
               "错过窗口 #{s[:missed_window_count]} | 可开工 #{s[:ready_action_count]} | " \
               "待师傅裁定 #{s[:pending_decision_count]} | 进行中返工 #{s[:active_remediation_count]}"
      wb[:open_windows].each do |it|
        io.puts "  ● [窗口开放] #{it[:order_no]} #{it[:artifact_name]}《#{it[:title]}》" \
                "目标层《#{it[:target_layer_name]}》剩余 #{it[:remaining_cn]}（窗口关 #{it[:window_end_cn]}）"
      end
      wb[:missed_windows].each do |it|
        io.puts "  ✗ [窗口错过] #{it[:order_no]} #{it[:artifact_name]}《#{it[:title]}》" \
                "已过窗口 #{it[:overdue_cn]}（窗口关 #{it[:window_end_cn]}），需磨漆补髹返工"
      end
      wb[:ready_actions].first(6).each do |it|
        io.puts "  → [可开工] #{it[:order_no]} #{it[:message]}"
      end
      raise '演示不变量失败：订单 A 的螺钿窗口此刻应为开放' unless wb[:open_windows].any? { |i| i[:order_no] == 'ORD-2026-001' }
      raise '演示不变量失败：订单 B 的螺钿窗口此刻应已错过' unless wb[:missed_windows].any? { |i| i[:order_no] == 'ORD-2026-002' }
    end

    def run_change_decision(io, store, now)
      io.puts "\n【4】客户追加复杂螺钿 → 服务算清两个方案，师傅裁定（不替师傅决定）"
      io.puts '-' * 72
      service = DecisionService.new(store)
      decision = service.create_pattern_change(
        'ORD-2026-001',
        { 'pattern_desc' => '追加九龙戏珠+回纹边框', 'pieces' => 18, 'area_cm2' => 120, 'detail' => 'complex' },
        now: now
      )
      decision.options.each do |o|
        io.puts "  方案 #{o.key}：#{o.label}"
        o.impact.each { |k, v| io.puts "      #{k}: #{v}" }
      end

      result = service.decide(decision.id, choice: 'add_cycle', decider: '王师傅',
                              note: '图案太密，一个窗口做不完，宁可多等一轮保住质量', now: now + 60)
      d = result[:decision]
      order = result[:order]
      io.puts "  师傅裁定：#{d.choice}（#{d.decider}）—— #{d.note}"
      new_layers = order.artifacts.first.layers.reject(&:applied?)
      new_ops = order.artifacts.first.operations.select { |o| o.change_id == decision.change_id }
      io.puts "  排程已调整：新增漆层 #{new_layers.map(&:id).join(',')}；新增工序 #{new_ops.map(&:title).join('；')}"

      planner = Planner.new
      plan = planner.plan_order(order, now: now + 60, readings: store.readings).first
      plan.op_plans.each do |op|
        next unless op.op.change_id
        io.puts "  新轮次排程：《#{op.op.title}》窗口 " \
                "#{TimeUtil.cn_time(op.window_start)} ~ #{TimeUtil.cn_time(op.window_end)}，" \
                "计划完成 #{TimeUtil.cn_time(op.scheduled_end)}，可行性=#{op.feasible}"
      end
      io.puts "  调整后整器预计完工：#{TimeUtil.cn_time(plan.planned_finish_at)}（交期 #{TimeUtil.cn_time(order.due_at)}）"
      raise '演示不变量失败：裁定 add_cycle 后应新增一层漆' unless order.artifacts.first.layers.size == 4
    end

    def run_remediation(io, store, now)
      io.puts "\n【5】订单 B 窗口已过 → 生成返工方案（磨除→补髹→新窗口重做）"
      io.puts '-' * 72
      order_b = store.find_order('ORD-2026-002')
      missed_op = order_b.all_operations.find { |o| o.kind == 'pearl' }
      service = RemediationService.new(store)
      result = service.create_for_missed_window(order_b.id, missed_op.id, now: now)
      rem = result[:remediation]
      io.puts "  返工单 #{rem.id}：#{rem.summary}"
      io.puts "  新增步骤：磨除工序 #{result[:strip_operation].id}、补髹层 #{result[:new_layer].id}、" \
              "重做工序 #{result[:redo_operation].id}"
      result[:plan].op_plan(result[:redo_operation].id).tap do |rp|
        io.puts "  重做窗口：#{TimeUtil.cn_time(rp.window_start)} ~ #{TimeUtil.cn_time(rp.window_end)}；" \
                "预计完成 #{TimeUtil.cn_time(rp.scheduled_end)}"
      end

      # 对比：同一补髹层若仍处在干冷气候下，到窗口要多久
      model = CureModel.new
      cold_k = model.climate_speed(14.0, 52.0)
      warm_k = model.climate_speed(26.0, 83.0)
      cold_tack = model.required_hours(:tack_free, 80.0) / cold_k
      warm_tack = model.required_hours(:tack_free, 80.0) / warm_k
      io.puts format('  气候对比：80μm 补髹层到不粘手，当前回暖气候约 %s；若仍是 14℃/52%% 干冷天气约 %s（相差 %.1f 倍）',
                     TimeUtil.cn_duration(warm_tack), TimeUtil.cn_duration(cold_tack), cold_tack / warm_tack)
      raise '演示不变量失败：返工应给出正的延误估算' unless rem.delay_hours && rem.delay_hours > 0
    end

    def run_wrinkle_self_check(io, now)
      io.puts "\n【6】起皱预防自检：后一道漆早于前一道干固门槛 → 排程必须报警"
      io.puts '-' * 72
      store = Store.new(path: nil)
      order = Order.new(id: store.new_id('ORD'), order_no: 'ORD-SELF', customer: '自检', title: '起皱风险样例')
      store.add_order(order)
      art = Artifact.new(id: store.new_id('ART'), order_id: order.id, name: '样例器物')
      order.artifacts << art
      l1 = Layer.new(id: store.new_id('LYR'), position: 1, name: '底漆', thickness_um: 60,
                     temp_c: 20, rh: 70, applied_at: now - 2 * 3600) # 2 小时前才上
      l2 = Layer.new(id: store.new_id('LYR'), position: 2, name: '面漆', thickness_um: 60,
                     temp_c: 20, rh: 70, applied_at: now - 30 * 60)    # 30 分钟前就盖上去了
      art.layers.concat([l1, l2])
      plan = Planner.new.plan_artifact(art, order, now: now, readings: [])
      risk = plan.warnings.find { |w| w['code'] == 'wrinkle_risk' }
      io.puts "  样例：底漆上漆 2h，面漆 30min 前已涂（底漆全干门槛远未到）"
      io.puts "  排程告警：#{risk ? risk['message'] : '（未检出！）'}"
      raise '演示不变量失败：应检出 wrinkle_risk' unless risk
      io.puts '  ✓ 起皱风险在排程阶段即被拦截提示，而不是等返工后才发现。'
    end
  end
end
