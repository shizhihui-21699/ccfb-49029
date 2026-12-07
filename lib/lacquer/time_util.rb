require 'time'

module Lacquer
  # 时间与工时的小工具。领域内部一律用 Time 对象，持久化/接口边界用 ISO8601 字符串。
  module TimeUtil
    module_function

    def parse(value)
      return nil if value.nil? || value.to_s.empty?
      return value if value.is_a?(Time)
      s = value.to_s
      begin
        Time.iso8601(s)
      rescue ArgumentError
        begin
          Time.parse(s)
        rescue ArgumentError
          nil
        end
      end
    end

    def iso(time)
      time.nil? ? nil : time.utc.iso8601
    end

    # 两个时刻之间的小时数（to - from）
    def hours(from, to)
      return nil if from.nil? || to.nil?
      (to - from) / 3600.0
    end

    def add_hours(time, hours)
      return nil if time.nil? || hours.nil?
      time + (hours.to_f * 3600)
    end

    def round1(hours)
      hours.nil? ? nil : hours.round(1)
    end

    # 把小时数翻译成作坊里好读的中文工期
    def cn_duration(hours)
      return '—' if hours.nil?
      h = hours.to_f
      return '干固停滞（温湿度不足）' if h.infinite? || h.nan?
      return "#{h.round(1)}小时" if h < 24
      days = (h / 24.0).floor
      rem = (h - days * 24.0).round(1)
      rem.zero? ? "#{days}天" : "#{days}天#{rem.to_i}小时"
    end

    def cn_time(time)
      return '—' if time.nil?
      time.getlocal.strftime('%m月%d日 %H:%M')
    end

    def cn_clock(time)
      return '—' if time.nil?
      time.getlocal.strftime('%H:%M')
    end
  end
end
