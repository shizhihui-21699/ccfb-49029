require_relative 'test_helper'

class WorkbenchTest < Minitest::Test
  def setup
    @store = demo_store
    @wb = Lacquer::Workbench.new(@store)
  end

  def test_demo_scenario_classifies_open_and_missed_windows
    wb = @wb.build(now: NOW)
    summary = wb[:summary]
    assert summary[:open_window_count] >= 1
    assert summary[:missed_window_count] >= 1
    assert summary[:ready_action_count] >= 1

    open_a = wb[:open_windows].find { |i| i[:order_no] == 'ORD-2026-001' }
    refute_nil open_a
    assert open_a[:remaining_hours] > 0
    assert_includes open_a[:target_layer_name], '螺钿地子'

    missed_b = wb[:missed_windows].find { |i| i[:order_no] == 'ORD-2026-002' }
    refute_nil missed_b
    assert missed_b[:overdue_hours] > 0
  end

  def test_pending_decision_appears_on_workbench
    service = Lacquer::DecisionService.new(@store)
    decision = service.create_pattern_change('ORD-2026-001',
                                              { 'pieces' => 18, 'area_cm2' => 120, 'detail' => 'complex' },
                                              now: NOW)
    wb = @wb.build(now: NOW)
    item = wb[:pending_decisions].find { |d| d[:decision_id] == decision.id }
    refute_nil item
    assert_equal 2, item[:options].size
    assert wb[:summary][:pending_decision_count] >= 1
  end

  def test_missed_window_with_active_remediation_moves_to_remediations
    order_b = @store.find_order('ORD-2026-002')
    missed_op = order_b.all_operations.find { |o| o.kind == 'pearl' }
    Lacquer::RemediationService.new(@store).create_for_missed_window(
      order_b.id, missed_op.id, now: NOW
    )
    wb = @wb.build(now: NOW)
    assert wb[:missed_windows].none? { |i| i[:order_no] == 'ORD-2026-002' }
    assert wb[:active_remediations].any? { |r| r['order_no'] == 'ORD-2026-002' }
  end
end
