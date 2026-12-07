require_relative 'test_helper'

class StorePersistenceTest < Minitest::Test
  def test_json_round_trip_preserves_orders_readings_and_ids
    path = tmp_store_path
    begin
      store = Lacquer::Store.new(path: path)
      Lacquer::Demo.populate(store, NOW)
      store.save!
      assert File.exist?(path)

      reloaded = Lacquer::Store.new(path: path)
      assert_equal 2, reloaded.orders.size
      assert_equal 12, reloaded.readings.size

      a = reloaded.find_order('ORD-2026-001')
      refute_nil a
      assert_equal '平遥古城·云锦阁', a.customer
      assert_equal 3, a.artifacts.first.layers.size
      assert_equal 3, a.artifacts.first.operations.size
      l3 = a.artifacts.first.layers.find { |l| l.position == 3 }
      assert_equal 45.0, l3.thickness_um
      assert_kind_of Time, l3.applied_at

      b = reloaded.find_order('ORD-2026-002')
      assert_equal 2, b.artifacts.first.layers.size
      assert_equal 6.0, b.all_operations.find { |o| o.kind == 'pearl' }.duration_hours

      # 重载后新编号不与已有编号冲突
      new_id = reloaded.new_id('ORD')
      assert_equal 'ORD-0003', new_id
    ensure
      FileUtils.rm_f(path)
      FileUtils.rm_rf(File.dirname(path)) if File.dirname(path).start_with?(Dir.tmpdir)
    end
  end

  def test_atomic_write_leaves_no_tmp_files
    path = tmp_store_path
    begin
      store = Lacquer::Store.new(path: path)
      store.add_order(Lacquer::Order.new(id: 'ORD-0001', order_no: 'ORD-0001', customer: 'x'))
      store.save!
      tmps = Dir.glob(File.join(File.dirname(path), '.workshop-*.tmp'))
      assert_empty tmps
    ensure
      FileUtils.rm_f(path)
    end
  end

  def test_corrupt_ledger_is_not_silently_overwritten
    path = tmp_store_path
    begin
      File.write(path, '{ not valid json')
      assert_raises(RuntimeError) { Lacquer::Store.new(path: path) }
    ensure
      FileUtils.rm_f(path)
    end
  end
end
