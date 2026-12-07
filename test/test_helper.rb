$LOAD_PATH.unshift(File.expand_path('../../lib', __FILE__))

require 'minitest/autorun'
require 'lacquer'
require 'json'
require 'tmpdir'
require 'fileutils'

module Lacquer
  module TestSupport
    # 固定的“当前时刻”（东八区 2026-12-08 10:00），所有场景相对它构造
    NOW = Time.iso8601('2026-12-08T10:00:00+08:00')

    def iso(hours_from_now)
      TimeUtil.iso(NOW + hours_from_now * 3600)
    end

    def time_at(hours_from_now)
      NOW + hours_from_now * 3600
    end

    def reading(ago_hours, temp_c, rh, zone: 'yinfang')
      Lacquer::EnvironmentReading.new(
        at: NOW - (ago_hours * 3600).to_i, temp_c: temp_c, rh: rh, zone: zone, source: 'test'
      )
    end

    def temp_store
      Lacquer::Store.new(path: nil)
    end

    def demo_store
      Lacquer::Demo.build_store(NOW)
    end

    def tmp_store_path
      File.join(Dir.mktmpdir, "lacquer-#{Process.pid}-#{Thread.current.object_id}.json")
    end
  end
end

Minitest::Test.include(Lacquer::TestSupport) if defined?(Minitest::Test)
