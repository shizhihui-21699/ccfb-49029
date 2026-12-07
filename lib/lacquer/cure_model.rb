require_relative 'time_util'

module Lacquer
  # 漆层干固阶段。作坊口径：
  #   wet        湿漆
  #   tacky      粘手（将干未干）
  #   tack_free  不粘手（表干）——描金/螺钿窗口的起点
  #   hard       完全硬（实干）——窗口终点；涂下一层/打磨退光的安全门槛
  STAGES = %w[wet tacky tack_free hard].freeze

  STAGE_LABELS = {
    'wet' => '湿漆',
    'tacky' => '粘手',
    'tack_free' => '不粘手（表干）',
    'hard' => '完全硬（实干）'
  }.freeze

  # 气候剖面：给定时刻返回 [温度℃, 相对湿度%]。
  # 可以是恒定荫房条件，也可以是一组预报/实测锚点。
  class ClimateProfile
    attr_reader :name, :points, :constant

    def initialize(name: '气候剖面', points: [], constant: nil)
      @name = name
      if constant
        @constant = [constant[0].to_f, constant[1].to_f]
        @points = []
      else
        @constant = nil
        @points = points.sort_by { |p| p[0].to_f }
      end
    end

    def self.constant(temp_c, rh, name: '恒定荫房条件')
      new(name: name, constant: [temp_c, rh])
    end

    # 用某区域最近一条温湿度记录作为“按当前条件延续”的预估剖面
    def self.from_readings(readings, zone: nil, fallback: [25.0, 80.0])
      rs = Array(readings).select do |r|
        zone.nil? || r.zone.nil? || r.zone.to_s.empty? || r.zone == zone
      end.sort_by { |r| r.at.to_i }
      return constant(fallback[0], fallback[1], name: '默认荫房 25℃/80%') if rs.empty?
      last = rs.last
      constant(last.temp_c, last.rh, name: "按最近温湿度延续（#{TimeUtil.cn_time(last.at)}）")
    end

    def conditions_at(time)
      return @constant if @constant
      return [@points.first[1], @points.first[2]] if time <= @points.first[0]
      @points.each_cons(2) do |a, b|
        return [a[1], a[2]] if time >= a[0] && time < b[0]
      end
      [@points.last[1], @points.last[2]]
    end

    # 供干固积分使用的条件锚点（只返回 from 之后的）
    def anchors(from_time)
      if @constant
        [[from_time, @constant[0], @constant[1]]]
      else
        @points.select { |p| p[0] >= from_time - 1 }.map { |p| [p[0], p[1], p[2]] }
      end
    end
  end

  # 干固参数模型。所有“标准工时”都以参考气候（25℃、80%RH）和参考厚度
  # （60μm）为基准；实际干固用等效工时累积：
  #
  #   k(T,RH) = 温度因子 * 湿度因子          （相对参考气候的干固速度倍率）
  #   厚度倍率 m(th) = (th / 参考厚度) ** 厚度指数
  #   达到某阶段所需等效工时 M = 基准工时 * m(th) * 模型校准 * 漆层校准
  #   累积等效工时 A = ∫ k(T,RH) dt
  #   阶段时刻 = A 首次达到 M 的时刻
  #
  # 该模型刻意保持透明、参数可由师傅的指触记录校准，而不是黑盒预测。
  class CureModel
    DEFAULTS = {
      ref_temp_c: 25.0,      # 荫房经典温区中心
      ref_rh: 80.0,          # 大漆漆酶适宜湿度
      temp_k: 0.10,          # 温度每偏离 1℃ 的速率对数系数（每 +10℃ 约 ×2.7）
      rh_floor: 45.0,        # 低于该湿度漆酶几乎不工作
      rh_cap: 1.35,          # 湿度因子上限（高湿不会无限快）
      rh_exponent: 1.0,
      ref_thickness_um: 60.0,
      thickness_exponent: 1.15, # 厚漆层干得更慢（偏非线性）
      tack_ref_hours: 4.0,   # 标准厚度/标准气候下到“不粘手”的小时数
      hard_ref_hours: 30.0,  # 到“完全硬”的小时数
      calibration: 1.0       # 作坊整体校准系数
    }.freeze

    attr_accessor(*DEFAULTS.keys)

    def initialize(attrs = {})
      DEFAULTS.each { |k, v| instance_variable_set(:"@#{k}", v) }
      attrs.each { |k, v| send(:"#{k}=", v) if respond_to?(:"#{k}=") }
    end

    def temperature_factor(temp_c)
      Math.exp(temp_k.to_f * (temp_c.to_f - ref_temp_c.to_f))
    end

    def humidity_factor(rh)
      span = ref_rh.to_f - rh_floor.to_f
      x = (rh.to_f - rh_floor.to_f) / span
      return 0.0 if x <= 0.0
      [x**rh_exponent.to_f, rh_cap.to_f].min
    end

    # 当前气候下相对参考条件的干固速度倍率（>1 更快，<1 更慢）
    def climate_speed(temp_c, rh)
      temperature_factor(temp_c) * humidity_factor(rh)
    end

    def thickness_multiplier(thickness_um)
      (thickness_um.to_f / ref_thickness_um.to_f)**thickness_exponent.to_f
    end

    # 达到指定阶段所需的“参考气候等效工时”
    def required_hours(stage, thickness_um, layer_scale: 1.0)
      base = stage.to_sym == :tack_free ? tack_ref_hours : hard_ref_hours
      base * thickness_multiplier(thickness_um) * calibration.to_f * layer_scale.to_f
    end

    def to_h
      DEFAULTS.keys.each_with_object({}) { |k, h| h[k.to_s] = send(k) }
    end

    def self.from_h(h)
      return new if h.nil? || h.empty?
      new(h.each_with_object({}) { |(k, v), out| out[k.to_sym] = v })
    end
  end

  # 一层漆的干固边界（两个关键里程碑 + 窗口）
  class Boundaries
    attr_accessor :start_at, :tack_free_at, :hard_at,
                  :tack_required_hours, :hard_required_hours,
                  :accrued_at_now, :now, :current_speed, :stalled,
                  :tack_source, :hard_source

    def initialize(attrs = {})
      attrs.each { |k, v| send(:"#{k}=", v) }
    end

    def window_start
      tack_free_at
    end

    def window_end
      hard_at
    end

    def window_hours
      TimeUtil.hours(tack_free_at, hard_at)
    end

    def total_hard_hours
      TimeUtil.hours(start_at, hard_at)
    end

    # 相对该阶段门槛的累积进度 0..1
    def progress(stage = :hard)
      req = stage.to_sym == :tack_free ? tack_required_hours : hard_required_hours
      return 0.0 if req.nil? || req.zero? || accrued_at_now.nil?
      (accrued_at_now.to_f / req).clamp(0.0, 1.0)
    end

    # 某时刻处于哪个阶段窗口：before_tack / open（不粘手~完全硬）/ closed（已硬）
    def stage_at(time)
      return :before_tack if tack_free_at.nil? || time < tack_free_at
      return :open if hard_at.nil? || time < hard_at
      :closed
    end

    # 窗口是否临近关闭：剩余 ≤ warn_hours，或剩余不足整个窗口的 25%
    def closing_soon?(time, warn_hours: 6.0)
      return false unless stage_at(time) == :open && hard_at
      remain = TimeUtil.hours(time, hard_at)
      win = window_hours || 0.0
      remain <= warn_hours || (win > 0 && remain <= win * 0.25)
    end

    def to_h
      {
        start_at: TimeUtil.iso(start_at),
        tack_free_at: TimeUtil.iso(tack_free_at),
        hard_at: TimeUtil.iso(hard_at),
        tack_source: tack_source || 'model',
        hard_source: hard_source || 'model',
        window_hours: window_hours&.round(2),
        total_hard_hours: total_hard_hours&.round(2),
        tack_progress: progress(:tack_free).round(3),
        hard_progress: progress(:hard).round(3),
        current_climate_speed: current_speed&.round(3),
        stalled: stalled == true
      }
    end
  end

  # 干固积分器：把“分段恒定的温湿度序列”积成等效工时，求里程碑时刻。
  class CureEngine
    def initialize(model = CureModel.new)
      @model = model
    end

    attr_reader :model

    # 构造积分段：[[段起点, 段终点(nil 表示无限延续), 温度, 湿度], ...]
    # 只包含“漆层上漆时气候 + 实测记录”，预报气候由 apply_forecast_tail 接在尾部。
    def build_segments(start_at, temp_c, rh, readings, zone = nil)
      anchors = [[start_at, temp_c.to_f, rh.to_f, 0]]
      Array(readings).each_with_index do |r, i|
        next unless r.respond_to?(:at) && r.at
        next if zone && r.respond_to?(:zone) && r.zone && !r.zone.to_s.empty? && r.zone != zone
        next if r.at < start_at - 1
        anchors << [r.at, r.temp_c.to_f, r.rh.to_f, i + 1]
      end
      # 按时间排序，同一时刻后加入的锚点覆盖先加入的
      sorted = anchors.sort_by { |a| [a[0].to_f, a[3]] }
      dedup = []
      sorted.each do |a|
        if !dedup.empty? && (a[0] - dedup.last[0]).abs < 1.0
          dedup[-1] = a
        else
          dedup << a
        end
      end
      dedup.each_with_index.map do |a, i|
        [a[0], dedup[i + 1] && dedup[i + 1][0], a[1], a[2]]
      end
    end

    # 把气候预报接到历史积分段之后：最后一个实测锚点之前的历史不动，
    # 尾部（最后一段 open segment）替换/细分为预报段。
    def apply_forecast_tail(segments, forecast)
      return segments if forecast.nil? || segments.empty?
      last_s = segments.last[0]
      anchors = Array(forecast.anchors(last_s))
      return segments if anchors.empty?
      anchors = anchors.map { |a| [a[0], a[1].to_f, a[2].to_f] }
      result = segments[0..-2] # 除最后 open 段外的已闭合段

      if anchors.first[0] > last_s + 1
        # 最后一个实测条件保持到第一个预报点
        result << [last_s, anchors.first[0], segments.last[2], segments.last[3]]
      end
      anchors.each_cons(2) do |a, b|
        result << [a[0], b[0], a[1], a[2]]
      end
      result << [anchors.last[0], nil, anchors.last[1], anchors.last[2]]
      result
    end

    # 前向投影：求 tack_free / hard 两个时刻
    def project(start_at, thickness_um, segments, layer_scale: 1.0)
      mt = @model.required_hours(:tack_free, thickness_um, layer_scale: layer_scale)
      mh = @model.required_hours(:hard, thickness_um, layer_scale: layer_scale)
      acc = 0.0
      tack_at = nil
      hard_at = nil
      last_k = nil
      stalled = false

      segments.each do |s, e, t, rh|
        k = @model.climate_speed(t, rh)
        last_k = k
        if k <= 1e-9
          stalled = true
          next
        end
        seg_hours = e.nil? ? nil : TimeUtil.hours(s, e)
        acc_end = seg_hours.nil? ? Float::INFINITY : acc + k * seg_hours

        if tack_at.nil? && mt > acc && mt <= acc_end
          tack_at = s + ((mt - acc) / k) * 3600.0
        end
        if hard_at.nil? && mh > acc && mh <= acc_end
          hard_at = s + ((mh - acc) / k) * 3600.0
        end

        acc = acc_end == Float::INFINITY ? mh : acc_end
      end

      Boundaries.new(
        start_at: start_at,
        tack_free_at: tack_at,
        hard_at: hard_at,
        tack_required_hours: mt,
        hard_required_hours: mh,
        current_speed: last_k,
        stalled: stalled
      )
    end

    # 积分到某一时刻为止的累积等效工时（用于进度条与师傅记录校准）
    def accrued_until(start_at, _thickness_um, segments, at)
      acc = 0.0
      segments.each do |s, e, t, rh|
        break if at <= s
        k = @model.climate_speed(t, rh)
        next if k <= 1e-9
        clip_end = e.nil? ? at : [e, at].min
        next if clip_end <= s
        acc += k * TimeUtil.hours(s, clip_end)
      end
      acc
    end

    # 结合漆层上的师傅指触记录，给出最终采用的边界（实测优先于模型）。
    # start_at / climate 供排程器对“尚未上漆”的计划层注入计算起点与气候假设。
    def boundaries_for_layer(layer, readings, now, forecast: nil, start_at: nil, climate: nil)
      start = start_at || layer.start_time
      return nil if start.nil?

      temp = layer.temp_c
      rh = layer.rh
      if climate
        temp, rh = climate
      elsif temp.nil? || rh.nil?
        c = (forecast && forecast.conditions_at(start)) || [@model.ref_temp_c, @model.ref_rh]
        temp ||= c[0]
        rh ||= c[1]
      end

      segments = build_segments(start, temp, rh, readings, layer.zone)
      segments = apply_forecast_tail(segments, forecast)
      scale = layer.cure_scale || 1.0
      b = project(start, layer.thickness_um, segments, layer_scale: scale)
      b.now = now
      b.accrued_at_now = now ? accrued_until(start, layer.thickness_um, segments, now) : nil
      b.tack_source = 'model'
      b.hard_source = 'model'

      if (obs = layer.observed_at(:tack_free))
        b.tack_free_at = obs
        b.tack_source = 'master_check'
      end
      if (obs = layer.observed_at(:hard))
        b.hard_at = obs
        b.hard_source = 'master_check'
      end
      b
    end
  end

  # 用师傅的指触实测校准某一层的厚度/工艺系数，使后续预测贴合本作坊实际
  module CureCalibrator
    module_function

    def learn(layer, stage, observed_at, engine, readings)
      return nil unless layer && observed_at && %w[tack_free hard].include?(stage.to_s)
      start = layer.start_time
      return layer.cure_scale if start.nil?
      temp = layer.temp_c || engine.model.ref_temp_c
      rh = layer.rh || engine.model.ref_rh
      segments = engine.build_segments(start, temp, rh, readings, layer.zone)
      accrued = engine.accrued_until(start, layer.thickness_um, segments, observed_at)
      base = engine.model.required_hours(stage, layer.thickness_um, layer_scale: 1.0)
      return layer.cure_scale if base.nil? || base <= 0 || accrued <= 0
      layer.cure_scale = (accrued / base).round(3)
    end
  end
end
