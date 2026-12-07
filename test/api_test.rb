require_relative 'test_helper'

class ApiRouterTest < Minitest::Test
  def setup
    @store = temp_store
    Lacquer::Demo.populate(@store, NOW)
    @router = Lacquer::Api::Router.new(@store)
  end

  def call(method, path, query = {}, body = {})
    status, payload = @router.handle(method, path, query, body)
    # 走一次 JSON 序列化往返，与 WEBrick 适配器的真实 HTTP 契约一致（键统一为字符串）
    [status, JSON.parse(JSON.generate(payload))]
  end

  def test_health_and_cure_model
    status, payload = call('GET', '/api/health')
    assert_equal 200, status
    assert payload['ok']
    assert_equal Lacquer::VERSION, payload['version']

    status, payload = call('GET', '/api/cure-model')
    assert_equal 200, status
    assert payload['model']['hard_ref_hours'] == 30.0
    assert payload['stage_labels']['tack_free']
  end

  def test_workbench_endpoint
    status, wb = call('GET', '/api/workbench', { 'at' => Lacquer::TimeUtil.iso(NOW) })
    assert_equal 200, status
    assert wb['summary']['open_window_count'] >= 1
    assert wb['summary']['missed_window_count'] >= 1
  end

  def test_list_and_detail_orders
    status, payload = call('GET', '/api/orders')
    assert_equal 200, status
    assert_equal 2, payload['orders'].size

    status, detail = call('GET', '/api/orders/ORD-2026-001',
                         { 'at' => Lacquer::TimeUtil.iso(NOW) })
    assert_equal 200, status
    assert_equal 'ORD-2026-001', detail['order']['order_no']
    assert_equal 1, detail['plans'].size
    assert_equal 3, detail['plans'].first['layers'].size
  end

  def test_create_order_with_layer_index_window_resolution
    body = {
      'customer' => '测试茶庄', 'title' => 'API 新建茶盘',
      'due_at' => Lacquer::TimeUtil.iso(NOW + 20 * 24 * 3600),
      'artifacts' => [{
        'name' => '茶盘',
        'layers' => [
          { 'name' => '底漆', 'thickness_um' => 70, 'temp_c' => 25, 'rh' => 80,
            'applied_at' => Lacquer::TimeUtil.iso(NOW - 4 * 24 * 3600) },
          { 'name' => '面漆', 'thickness_um' => 50, 'temp_c' => 25, 'rh' => 80,
            'applied_at' => Lacquer::TimeUtil.iso(NOW - 2 * 24 * 3600) }
        ],
        'operations' => [
          { 'kind' => 'pearl', 'title' => '螺钿茶纹', 'window_layer_index' => 1,
            'duration_hours' => 5 },
          { 'kind' => 'grind', 'title' => '打磨', 'all_layers' => true,
            'requires_stage' => 'hard', 'duration_hours' => 8, 'after_index' => [0] }
        ]
      }]
    }
    status, payload = call('POST', '/api/orders', {}, body)
    assert_equal 201, status, payload
    order = payload['order']
    assert_equal 2, order['artifacts'].first['layers'].size
    pearl = order['artifacts'].first['operations'].find { |o| o['kind'] == 'pearl' }
    assert_equal order['artifacts'].first['layers'][1]['id'], pearl['window_layer_id']
    grind = order['artifacts'].first['operations'].find { |o| o['kind'] == 'grind' }
    assert_equal [pearl['id']], grind['after_op_ids']

    status, listing = call('GET', '/api/orders')
    assert_equal 3, listing['orders'].size
  end

  def test_reading_check_and_operation_recording
    status, payload = call('POST', '/api/orders/ORD-2026-001/readings', {},
                           { 'temp_c' => 24.5, 'rh' => 79, 'at' => Lacquer::TimeUtil.iso(NOW) })
    assert_equal 201, status
    assert_equal 13, @store.readings.size

    layer = @store.find_order('ORD-2026-001').artifacts.first.layers.find { |l| l.position == 3 }
    status, payload = call('POST', "/api/layers/#{layer.id}/checks", {},
                           { 'stage' => 'tacky', 'checker' => '李师傅',
                             'at' => Lacquer::TimeUtil.iso(NOW - 1 * 3600) })
    assert_equal 201, status
    assert_equal 'tacky', payload['check']['stage']

    pearl = @store.find_order('ORD-2026-001').all_operations.find { |o| o.kind == 'pearl' }
    status, _ = call('POST', "/api/operations/#{pearl.id}/start", {},
                      { 'at' => Lacquer::TimeUtil.iso(NOW) })
    assert_equal 200, status
    op = @store.find_order('ORD-2026-001').find_operation(pearl.id)
    assert_equal 'in_progress', op.status

    status, payload = call('POST', "/api/operations/#{pearl.id}/complete", {},
                           { 'at' => Lacquer::TimeUtil.iso(NOW + 4 * 3600) })
    assert_equal 200, status
    assert_equal 'done', payload['operation']['status']
  end

  def test_change_decision_flow_over_http
    status, payload = call('POST', '/api/orders/ORD-2026-001/changes', {},
                           { 'pieces' => 18, 'area_cm2' => 120, 'detail' => 'complex',
                             'at' => Lacquer::TimeUtil.iso(NOW) })
    assert_equal 201, status, payload
    decision_id = payload['decision']['id']
    assert_equal 2, payload['decision']['options'].size

    status, payload = call('POST', "/api/decisions/#{decision_id}", {},
                            { 'choice' => 'add_cycle', 'decider' => '王师傅',
                              'note' => '多等一轮', 'at' => Lacquer::TimeUtil.iso(NOW + 60) })
    assert_equal 200, status, payload
    assert_equal 'add_cycle', payload['decision']['choice']
    order = @store.find_order('ORD-2026-001')
    assert_equal 4, order.artifacts.first.layers.size
  end

  def test_remediation_endpoint
    order_b = @store.find_order('ORD-2026-002')
    missed = order_b.all_operations.find { |o| o.kind == 'pearl' }
    status, payload = call('POST', '/api/orders/ORD-2026-002/remediations', {},
                            { 'operation_id' => missed.id, 'at' => Lacquer::TimeUtil.iso(NOW) })
    assert_equal 201, status, payload
    assert_includes payload['remediation']['summary'], '返工'
    assert payload['plan']['operations'].any? { |o| o['title'].include?('重做') }
  end

  def test_unknown_route_and_bad_input
    status, payload = call('GET', '/api/nope')
    assert_equal 404, status
    assert_equal 'not_found', payload['error']

    status, payload = call('POST', '/api/decisions/DEC-NOPE', {},
                           { 'choice' => 'x', 'decider' => '王师傅' })
    assert_equal 404, status
  end

  def test_defect_report
    status, payload = call('POST', '/api/orders/ORD-2026-001/defects', {},
                           { 'kind' => 'wrinkle', 'severity' => 'major',
                             'description' => '边角起皱', 'cause' => '上一层未全干' })
    assert_equal 201, status
    assert_equal 'wrinkle', payload['defect']['kind']
  end
end
