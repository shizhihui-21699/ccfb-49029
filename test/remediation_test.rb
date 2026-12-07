require_relative 'test_helper'

class RemediationServiceTest < Minitest::Test
  def setup
    @store = demo_store
    @service = Lacquer::RemediationService.new(@store)
    @order = @store.find_order('ORD-2026-002')
    @missed_op = @order.all_operations.find { |o| o.kind == 'pearl' }
  end

  def test_missed_window_generates_strip_recoat_redo_plan
    result = @service.create_for_missed_window(@order.id, @missed_op.id, now: NOW)
    rem = result[:remediation]

    assert_equal 'active', rem.status
    assert_equal @missed_op.id, rem.operation_id
    assert rem.delay_hours > 0
    assert_includes rem.summary, '磨除'
    assert_includes rem.summary, '补髹'

    art = @order.artifacts.first
    strip = result[:strip_operation]
    new_layer = result[:new_layer]
    redo_op = result[:redo_operation]

    assert_equal 'grind', strip.kind
    assert_equal 'strip_failed_coat', strip.meta['purpose']
    assert_equal [strip.id], new_layer.after_op_ids
    assert_equal @missed_op.window_layer_id, new_layer.replaces_layer_id
    assert_equal redo_op.window_layer_id, new_layer.id
    assert_equal [strip.id], redo_op.after_op_ids
    assert_equal rem.id, redo_op.remediation_id

    plan = result[:plan]
    redo_plan = plan.op_plan(redo_op.id)
    assert redo_plan.window_start > NOW # 新窗口在未来
    assert redo_plan.scheduled_end > redo_plan.window_start
    assert @order.remediations.include?(rem)
  end

  def test_non_window_operation_cannot_trigger_remediation
    grind = @order.all_operations.find { |o| o.kind == 'grind' }
    assert_raises(Lacquer::ValidationError) do
      @service.create_for_missed_window(@order.id, grind.id, now: NOW)
    end
  end

  def test_remediation_can_be_marked_done
    result = @service.create_for_missed_window(@order.id, @missed_op.id, now: NOW)
    rem = @service.complete(result[:remediation].id, now: NOW + 2 * 24 * 3600)
    assert_equal 'done', rem.status
  end
end
