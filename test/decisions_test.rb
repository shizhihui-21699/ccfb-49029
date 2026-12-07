require_relative 'test_helper'

class DecisionServiceTest < Minitest::Test
  def setup
    @store = demo_store
    @service = Lacquer::DecisionService.new(@store)
    @order = @store.find_order('ORD-2026-001')
  end

  def create_change
    @service.create_pattern_change(
      @order.id,
      { 'pattern_desc' => '九龙戏珠', 'pieces' => 18, 'area_cm2' => 120, 'detail' => 'complex' },
      now: NOW
    )
  end

  def test_change_creates_two_quantified_options_and_pending_decision
    d = create_change
    assert_equal 'pending', d.status
    keys = d.options.map(&:key)
    assert_equal %w[proceed add_cycle], keys

    proceed = d.option('proceed').impact
    add = d.option('add_cycle').impact

    assert_in_delta 17.5, proceed['work_hours'], 0.1
    assert_equal false, proceed['fits_window'] # 剩余窗口约 8.5h，装不下 17.5h
    assert proceed['window_remaining_hours'] < 10
    assert add['extra_cure_hours'] > 20
    assert add['delay_hours'] > 24
    assert add['new_window_hours'] > 15
    assert_includes add['delay_cn'], '天'
  end

  def test_master_choosing_add_cycle_inserts_layer_and_window_op
    d = create_change
    before_layers = @order.artifacts.first.layers.size

    result = @service.decide(d.id, choice: 'add_cycle', decider: '王师傅',
                             note: '图案太密，多等一轮', now: NOW + 60)
    decided = result[:decision]
    assert_equal 'decided', decided.status
    assert_equal 'add_cycle', decided.choice
    assert_equal '王师傅', decided.decider

    art = @order.artifacts.first
    assert_equal before_layers + 1, art.layers.size
    new_layer = art.layers.max_by(&:position)
    assert_equal 60.0, new_layer.thickness_um
    assert_equal d.change_id, new_layer.source_change_id

    new_op = art.operations.find { |o| o.change_id == d.change_id && o.kind == 'pearl' }
    refute_nil new_op
    assert_equal new_layer.id, new_op.window_layer_id

    # 新窗口装得下追加工时，排程可行
    plan = Lacquer::Planner.new.plan_artifact(art, @order, now: NOW + 60, readings: @store.readings)
    op_plan = plan.op_plan(new_op.id)
    assert op_plan.feasible
    refute op_plan.missed
  end

  def test_master_choosing_proceed_keeps_structure_and_records_judgement
    d = create_change
    result = @service.decide(d.id, choice: 'proceed', decider: '李师傅', now: NOW + 60)
    art = @order.artifacts.first
    assert_equal 3, art.layers.size # 不新增干固轮次
    pearl = art.operations.find { |o| o.kind == 'pearl' && o.change_id.nil? }
    assert_equal 'proceed', pearl.meta['change_decision']['choice']
    assert_equal 17.5, pearl.duration_hours
    assert_equal 'decided', result[:order].changes.first.status
  end

  def test_invalid_choice_and_double_decision_are_rejected
    d = create_change
    assert_raises(Lacquer::ValidationError) do
      @service.decide(d.id, choice: 'magic', decider: '王师傅', now: NOW)
    end
    @service.decide(d.id, choice: 'proceed', decider: '王师傅', now: NOW)
    assert_raises(Lacquer::ConflictError) do
      @service.decide(d.id, choice: 'add_cycle', decider: '王师傅', now: NOW)
    end
  end
end
