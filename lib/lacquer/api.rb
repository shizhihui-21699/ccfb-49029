require 'json'
require_relative 'store'
require_relative 'planner'
require_relative 'workbench'
require_relative 'decisions'
require_relative 'remediation'

module Lacquer
  module Api
    # 与传输无关的 JSON 路由：handle(method, path, query, body) -> [status, payload_hash]
    # 测试可直接调用；WEBrick 适配器（Server）负责解析 HTTP。
    class Router
      def initialize(store, planner: Planner.new, workbench: nil,
                     decision_service: nil, remediation_service: nil)
        @store = store
        @planner = planner
        @workbench = workbench || Workbench.new(store, planner: planner)
        @decision_service = decision_service || DecisionService.new(store, planner: planner)
        @remediation_service = remediation_service || RemediationService.new(store, planner: planner)
      end

      # [HTTP方法, 路径正则, 动作名]
      ROUTES = [
        ['GET',  %r{\A/api/health\z}, :health],
        ['GET',  %r{\A/api/cure-model\z}, :cure_model],
        ['GET',  %r{\A/api/readings\z}, :list_readings],
        ['GET',  %r{\A/api/workbench\z}, :workbench],
        ['GET',  %r{\A/api/orders\z}, :list_orders],
        ['POST', %r{\A/api/orders\z}, :create_order],
        ['GET',  %r{\A/api/orders/([^/]+)\z}, :order_detail],
        ['POST', %r{\A/api/orders/([^/]+)/readings\z}, :add_reading],
        ['POST', %r{\A/api/orders/([^/]+)/changes\z}, :create_change],
        ['POST', %r{\A/api/orders/([^/]+)/remediations\z}, :create_remediation],
        ['POST', %r{\A/api/orders/([^/]+)/defects\z}, :add_defect],
        ['POST', %r{\A/api/layers/([^/]+)/apply\z}, :apply_layer],
        ['POST', %r{\A/api/layers/([^/]+)/checks\z}, :add_check],
        ['POST', %r{\A/api/operations/([^/]+)/start\z}, :start_operation],
        ['POST', %r{\A/api/operations/([^/]+)/complete\z}, :complete_operation],
        ['POST', %r{\A/api/decisions/([^/]+)\z}, :decide]
      ].freeze

      def handle(method, path, query = {}, body = {})
        query ||= {}
        body ||= {}
        ROUTES.each do |matcher, pattern, action|
          next unless matcher == method.to_s.upcase
          md = pattern.match(path)
          next unless md
          return dispatch(action, md.captures, query, body)
        end
        [404, { 'error' => 'not_found', 'message' => "无此接口: #{method} #{path}" }]
      rescue NotFoundError => e
        [404, { 'error' => 'not_found', 'message' => e.message }]
      rescue ValidationError, ArgumentError, TypeError => e
        [400, { 'error' => 'bad_request', 'message' => e.message }]
      rescue ConflictError => e
        [409, { 'error' => 'conflict', 'message' => e.message }]
      rescue StandardError => e
        [500, { 'error' => 'internal', 'message' => e.message, 'exception' => e.class.name }]
      end

      private

      def at_time(query_or_body, key = 'at')
        TimeUtil.parse(query_or_body[key] || query_or_body[:at]) || Time.now
      end

      def plans_for(order, now)
        @planner.plan_order(order, now: now, readings: @store.readings).map(&:to_h)
      end

      def find_layer!(layer_id)
        @store.orders.each do |o|
          l = o.find_layer(layer_id)
          return [o, l] if l
        end
        raise NotFoundError, "漆层不存在: #{layer_id}"
      end

      def find_operation!(op_id)
        @store.orders.each do |o|
          op = o.find_operation(op_id)
          return [o, op] if op
        end
        raise NotFoundError, "工序不存在: #{op_id}"
      end

      def dispatch(action, captures, query, body)
        case action
        when :health
          [200, { 'ok' => true, 'service' => 'lacquer-workshop', 'version' => Lacquer::VERSION,
                  'time' => TimeUtil.iso(Time.now), 'orders' => @store.orders.size }]

        when :cure_model
          [200, { 'model' => CureModel.new.to_h, 'stage_labels' => STAGE_LABELS,
                  'op_kinds' => OP_KINDS, 'pattern_estimate' => {
                    'base_hours' => PatternEstimate::BASE_HOURS,
                    'per_piece_hours' => PatternEstimate::PER_PIECE_HOURS,
                    'per_cm2_hours' => PatternEstimate::PER_CM2_HOURS,
                    'detail_bonus_hours' => PatternEstimate::DETAIL_BONUS_HOURS,
                    'supplement_thickness_um' => PatternEstimate::SUPPLEMENT_THICKNESS_UM
                  } }]

        when :list_readings
          recent = @store.readings.sort_by(&:at).last(30).reverse
          [200, { 'readings' => recent.map(&:to_h), 'latest' => @store.readings.last&.to_h }]

        when :workbench
          now = TimeUtil.parse(query['at']) || Time.now
          [200, @workbench.build(now: now)]

        when :list_orders
          [200, { 'orders' => @store.orders.map(&:to_h) }]

        when :create_order
          create_order(body)

        when :order_detail
          order = @store.find_order!(captures[0])
          now = TimeUtil.parse(query['at']) || Time.now
          [200, { 'order' => order.to_h, 'plans' => plans_for(order, now) }]

        when :add_reading
          order = @store.find_order!(captures[0])
          reading = @store.add_reading(
            at: body['at'] ? TimeUtil.parse(body['at']) : Time.now,
            temp_c: body['temp_c'] || body[:temp_c],
            rh: body['rh'] || body[:rh],
            zone: body['zone'] || body[:zone] || 'yinfang',
            source: body['source'] || 'api'
          )
          @store.save!
          [201, { 'reading' => reading.to_h, 'order_id' => order.id }]

        when :create_change
          decision = @decision_service.create_pattern_change(captures[0], body, now: at_time(body))
          [201, { 'decision' => decision.to_h }]

        when :decide
          result = @decision_service.decide(
            captures[0],
            choice: body['choice'] || body[:choice],
            decider: body['decider'] || body[:decider] || '师傅',
            note: body['note'] || body[:note],
            now: at_time(body)
          )
          [200, { 'decision' => result[:decision].to_h, 'order' => result[:order].to_h }]

        when :create_remediation
          result = @remediation_service.create_for_missed_window(
            captures[0], body['operation_id'] || body[:operation_id], now: at_time(body),
            reason: body['reason'] || 'window_closed'
          )
          [201, { 'remediation' => result[:remediation].to_h, 'plan' => result[:plan].to_h }]

        when :add_defect
          order = @store.find_order!(captures[0])
          defect = Defect.new(
            id: @store.new_id('DEF'), kind: body['kind'] || 'wrinkle',
            severity: body['severity'] || 'major', layer_id: body['layer_id'],
            description: body['description'] || body['note'], cause: body['cause'],
            reported_at: at_time(body)
          )
          order.defects << defect
          @store.save!
          [201, { 'defect' => defect.to_h }]

        when :apply_layer
          _order, layer = find_layer!(captures[0])
          layer.applied_at = at_time(body)
          if body['temp_c'] || body[:temp_c]
            layer.temp_c = (body['temp_c'] || body[:temp_c]).to_f
            layer.rh = (body['rh'] || body[:rh]).to_f
          elsif layer.temp_c.nil? || layer.rh.nil?
            latest = @store.readings_for_zone(layer.zone).last
            if latest
              layer.temp_c = latest.temp_c
              layer.rh = latest.rh
            end
          end
          @store.save!
          [200, { 'layer' => layer.to_h }]

        when :add_check
          _order, layer = find_layer!(captures[0])
          check = CureCheck.new(
            id: @store.new_id('CHK'), at: at_time(body),
            stage: body['stage'] || body[:stage],
            checker: body['checker'] || body[:checker] || '师傅',
            note: body['note'] || body[:note]
          )
          layer.add_check(check)
          if %w[tack_free hard].include?(check.stage) && body['calibrate'] != false
            CureCalibrator.learn(layer, check.stage, check.at, @planner.engine, @store.readings)
          end
          @store.save!
          [201, { 'check' => check.to_h, 'layer' => layer.to_h }]

        when :start_operation
          _order, op = find_operation!(captures[0])
          op.status = 'in_progress'
          op.actual_start = at_time(body)
          @store.save!
          [200, { 'operation' => op.to_h }]

        when :complete_operation
          _order, op = find_operation!(captures[0])
          op.status = 'done'
          op.actual_end = at_time(body)
          op.actual_start ||= op.actual_end - op.duration_hours * 3600
          @store.save!
          [200, { 'operation' => op.to_h }]

        else
          [404, { 'error' => 'not_found', 'message' => "未知动作: #{action}" }]
        end
      end

      def create_order(body)
        order = Order.new(
          id: @store.new_id('ORD'),
          order_no: body['order_no'] || body[:order_no],
          customer: body['customer'] || body[:customer] || '未知客户',
          title: body['title'] || body[:title] || '漆器订单',
          due_at: body['due_at'] || body[:due_at],
          status: body['status'] || 'in_progress',
          note: body['note'] || body[:note]
        )
        order.order_no ||= order.id
        @store.add_order(order)

        Array(body['artifacts'] || body[:artifacts]).each do |ah|
          artifact = Artifact.new(id: @store.new_id('ART'), order_id: order.id,
                                  name: ah['name'] || ah[:name] || '器物')
          order.artifacts << artifact

          Array(ah['layers'] || ah[:layers]).each_with_index do |lh, i|
            attrs = lh.is_a?(Hash) ? lh : {}
            layer = Layer.new(attrs.merge('id' => @store.new_id('LYR'),
                                          'position' => attrs['position'] || attrs[:position] || (i + 1)))
            artifact.layers << layer
          end

          op_specs = Array(ah['operations'] || ah[:operations])
          ops = op_specs.each_with_index.map do |oh, i|
            attrs = oh.is_a?(Hash) ? oh : {}
            Operation.new(attrs.merge('id' => @store.new_id('OP')))
          end
          ops.each_with_index do |op, i|
            spec = op_specs[i] || {}
            if op.window_layer_id.nil?
              idx = spec['window_layer_index'] || spec[:window_layer_index]
              op.window_layer_id = artifact.layers[idx.to_i]&.id if idx
            end
            if op.stage_layer_id.nil?
              idx = spec['stage_layer_index'] || spec[:stage_layer_index]
              op.stage_layer_id = artifact.layers[idx.to_i]&.id if idx
            end
            after = spec['after_index'] || spec[:after_index]
            if after
              indexes = Array(after).map(&:to_i)
              op.after_op_ids = indexes.map { |j| ops[j]&.id }.compact
            end
            artifact.operations << op
          end
        end

        @store.save!
        now = Time.now
        [201, { 'order' => order.to_h, 'plans' => plans_for(order, now) }]
      end
    end
  end
end
