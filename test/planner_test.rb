require_relative 'test_helper'

class PlannerTest < Minitest::Test
  def setup
    @planner = Lacquer::Planner.new
    @now = NOW
  end

  def build_artifact(layers:, operations: [], id: 'ART-T')
    order = Lacquer::Order.new(id: 'ORD-T', order_no: 'ORD-T', customer: '测试客户',
                               title: '测试器物', due_at: @now + 30 * 24 * 3600)
    art = Lacquer::Artifact.new(id: id, order_id: order.id, name: '测试器物',
                                layers: layers, operations: operations)
    order.artifacts << art
    [order, art]
  end

  def planned_layer(id, position, thickness:, temp: 25.0, rh: 80.0, applied_at: nil, gate: 'hard')
    Lacquer::Layer.new(id: id, position: position, name: "层#{position}",
                       thickness_um: thickness, temp_c: temp, rh: rh,
                       applied_at: applied_at, coat_gate: gate)
  end

  def test_next_coat_starts_only_after_previous_gate
    l1 = planned_layer('LYR-1', 1, thickness: 60) # 计划层，理想气候 → 全干 30h
    l2 = planned_layer('LYR-2', 2, thickness: 60)
    _order, art = build_artifact(layers: [l1, l2])

    plan = @planner.plan_artifact(art, _order, now: @now, readings: [])
    lp1 = plan.layer_plan('LYR-1')
    lp2 = plan.layer_plan('LYR-2')

    assert_in_delta 30.0, Lacquer::TimeUtil.hours(@now, lp1.gate_at), 0.05
    # 第二层起点被第一层全干门槛顶到 +30h，其全干在 +60h
    assert_in_delta 30.0, Lacquer::TimeUtil.hours(@now, lp2.start_at), 0.05
    assert_in_delta 60.0, Lacquer::TimeUtil.hours(@now, lp2.gate_at), 0.1
  end

  def test_thickest_layer_is_bottleneck
    thin = planned_layer('LYR-T', 1, thickness: 30)
    thick = planned_layer('LYR-K', 2, thickness: 120)
    _order, art = build_artifact(layers: [thin, thick])
    plan = @planner.plan_artifact(art, _order, now: @now, readings: [])
    assert_equal 'LYR-K', plan.bottleneck_layer_plan.layer.id
    assert_includes plan.bottleneck_summary, '最慢层'
  end

  def test_window_open_then_closed_with_time
    l3 = planned_layer('LYR-W', 3, thickness: 45, applied_at: @now - 10 * 3600)
    pearl = Lacquer::Operation.new(id: 'OP-P', kind: 'pearl', title: '螺钿',
                                   window_layer_id: 'LYR-W', duration_hours: 6)
    _order, art = build_artifact(layers: [l3], operations: [pearl])

    plan_now = @planner.plan_artifact(art, _order, now: @now, readings: [])
    op = plan_now.op_plan('OP-P')
    assert_equal 'window_open', op.status_now
    assert op.window_end > @now
    assert op.scheduled_end <= op.window_end + 1 # 6h 工序在剩余窗口内装得下

    plan_later = @planner.plan_artifact(art, _order, now: @now + 30 * 3600, readings: [])
    op_later = plan_later.op_plan('OP-P')
    assert_equal 'window_closed', op_later.status_now
    assert op_later.missed
    assert_includes plan_later.warnings.map { |w| w['code'] }, 'window_missed'
  end

  def test_missed_window_when_hard_already_passed
    # 80μm 厚层在 16℃/58% 下全干约 277h；400h 前上漆 → 窗口早已关闭
    layer = planned_layer('LYR-M', 1, thickness: 80, temp: 16, rh: 58,
                         applied_at: @now - 400 * 3600)
    pearl = Lacquer::Operation.new(id: 'OP-M', kind: 'gold', title: '描金',
                                   window_layer_id: 'LYR-M', duration_hours: 4)
    _order, art = build_artifact(layers: [layer], operations: [pearl])
    plan = @planner.plan_artifact(art, _order, now: @now, readings: [])
    op = plan.op_plan('OP-M')
    assert op.missed
    assert_equal 'window_closed', op.status_now
    assert op.reasons.any? { |r| r.include?('窗口已关闭') }
  end

  def test_wrinkle_risk_flagged_when_coat_too_early
    l1 = planned_layer('LYR-W1', 1, thickness: 60, applied_at: @now - 2 * 3600)
    l2 = planned_layer('LYR-W2', 2, thickness: 60, applied_at: @now - 30 * 60)
    _order, art = build_artifact(layers: [l1, l2])
    plan = @planner.plan_artifact(art, _order, now: @now, readings: [])
    risk = plan.warnings.find { |w| w['code'] == 'wrinkle_risk' }
    refute_nil risk
    assert_includes risk['message'], '起皱风险'
  end

  def test_finish_grind_all_layers_waits_for_slowest_hard
    fast = planned_layer('LYR-F', 1, thickness: 30, applied_at: @now - 40 * 3600)
    slow = planned_layer('LYR-S', 2, thickness: 120, applied_at: @now - 40 * 3600)
    grind = Lacquer::Operation.new(id: 'OP-G', kind: 'grind', title: '打磨退光',
                                    all_layers: true, requires_stage: 'hard', duration_hours: 10)
    _order, art = build_artifact(layers: [fast, slow], operations: [grind])
    plan = @planner.plan_artifact(art, _order, now: @now, readings: [])
    op = plan.op_plan('OP-G')
    slow_hard = plan.layer_plan('LYR-S').boundaries.hard_at
    assert_in_delta slow_hard, op.ready_at, 1
    assert_equal 'waiting_cure', op.status_now # 慢层还没全干
  end

  def test_operation_dependency_orders_schedule
    a = Lacquer::Operation.new(id: 'OP-A', kind: 'grind', title: '磨',
                               stage_layer_id: 'LYR-1', requires_stage: 'hard', duration_hours: 3)
    b = Lacquer::Operation.new(id: 'OP-B', kind: 'polish', title: '推',
                               stage_layer_id: 'LYR-1', requires_stage: 'hard',
                               duration_hours: 2, after_op_ids: ['OP-A'])
    layer = planned_layer('LYR-1', 1, thickness: 60, applied_at: @now - 100 * 3600)
    _order, art = build_artifact(layers: [layer], operations: [a, b])
    plan = @planner.plan_artifact(art, _order, now: @now, readings: [])
    assert plan.op_plan('OP-B').scheduled_start >= plan.op_plan('OP-A').scheduled_end
  end

  def test_done_operation_uses_actual_times
    op = Lacquer::Operation.new(id: 'OP-D', kind: 'pearl', title: '已完成螺钿',
                                window_layer_id: 'LYR-D', duration_hours: 5, status: 'done',
                                actual_start: @now - 3 * 3600, actual_end: @now - 1 * 3600)
    layer = planned_layer('LYR-D', 1, thickness: 45, applied_at: @now - 20 * 3600)
    _order, art = build_artifact(layers: [layer], operations: [op])
    plan = @planner.plan_artifact(art, _order, now: @now, readings: [])
    assert_equal 'done', plan.op_plan('OP-D').status_now
    assert_equal @now - 1 * 3600, plan.op_plan('OP-D').scheduled_end
  end

  def test_deadline_risk_warning
    l1 = planned_layer('LYR-DL', 1, thickness: 120) # 计划层全干约 66h+
    order, art = build_artifact(layers: [l1])
    order.due_at = @now + 10 * 3600 # 10 小时后就要交
    plan = @planner.plan_artifact(art, order, now: @now, readings: [])
    assert_includes plan.warnings.map { |w| w['code'] }, 'deadline_risk'
  end
end
