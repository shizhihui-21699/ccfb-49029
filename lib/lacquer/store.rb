require 'json'
require 'fileutils'
require 'tmpdir'
require_relative 'models'

module Lacquer
  # 极简 JSON 文件仓储：作坊单机服务足够；领域对象与持久化格式一一对应。
  # path 为 nil 时纯内存（测试用）。
  class Store
    attr_reader :path, :orders, :readings, :seq

    def initialize(path: nil)
      @path = path
      @mutex = Mutex.new
      @seq = Hash.new(0)
      @orders = []
      @readings = []
      if path && File.exist?(path)
        load!
      else
        rebuild_seq!
      end
    end

    # 生成业务编号，如 ORD-0001 / LYR-0003 / OP-0012
    def new_id(prefix)
      @mutex.synchronize do
        @seq[prefix] += 1
        format('%s-%04d', prefix, @seq[prefix])
      end
    end

    def add_order(order)
      @mutex.synchronize { @orders << order }
      order
    end

    def find_order(id)
      @orders.find { |o| o.id == id || o.order_no == id }
    end

    def find_order!(id)
      order = find_order(id)
      raise NotFoundError, "订单不存在: #{id}" if order.nil?
      order
    end

    def find_decision!(id)
      @orders.each do |o|
        d = o.find_decision(id)
        return [o, d] if d
      end
      raise NotFoundError, "裁定不存在: #{id}"
    end

    def add_reading(attrs)
      reading = EnvironmentReading.new(attrs)
      reading.id ||= new_id('RDG')
      @mutex.synchronize { @readings << reading }
      reading
    end

    def readings_for_zone(zone = nil)
      @readings.select { |r| r.matches_zone?(zone) }.sort_by(&:at)
    end

    def empty?
      @orders.empty? && @readings.empty?
    end

    def save!
      return unless @path
      @mutex.synchronize do
        dir = File.dirname(@path)
        FileUtils.mkdir_p(dir)
        data = {
          'version' => 1,
          'seq' => @seq,
          'readings' => @readings.map(&:to_h),
          'orders' => @orders.map(&:to_h)
        }
        # 原子替换：先写临时文件再 rename，避免写到一半损坏台账
        tmp = File.join(dir, ".workshop-#{Process.pid}-#{Thread.current.object_id}.tmp")
        File.write(tmp, JSON.pretty_generate(data))
        File.rename(tmp, @path)
      end
      true
    end

    def load!
      raw = JSON.parse(File.read(@path))
      @seq = Hash.new(0)
      (raw['seq'] || {}).each { |k, v| @seq[k] = v.to_i }
      @readings = Array(raw['readings']).map { |h| EnvironmentReading.from_h(h) }
      @orders = Array(raw['orders']).map { |h| Order.from_h(h) }
      rebuild_seq!
    rescue JSON::ParserError => e
      raise "台账文件损坏，拒绝覆盖: #{@path} (#{e.message})"
    end

    private

    # 从已有编号里恢复计数器，防止重载后编号重复
    def rebuild_seq!
      scan = lambda do |id|
        next unless id.is_a?(String) && id =~ /\A([A-Z]+)-(\d+)\z/
        prefix, n = Regexp.last_match(1), Regexp.last_match(2).to_i
        @seq[prefix] = [@seq[prefix], n].max
      end
      @readings.each { |r| scan.call(r.id) }
      @orders.each do |o|
        scan.call(o.id)
        o.artifacts.each do |a|
          scan.call(a.id)
          a.layers.each { |l| scan.call(l.id) }
          a.operations.each { |op| scan.call(op.id) }
        end
        o.changes.each { |c| scan.call(c.id) }
        o.decisions.each { |d| scan.call(d.id) }
        o.defects.each { |d| scan.call(d.id) }
        o.remediations.each { |r| scan.call(r.id) }
      end
    end
  end

  class NotFoundError < StandardError; end
  class ConflictError < StandardError; end
  class ValidationError < StandardError; end
end
