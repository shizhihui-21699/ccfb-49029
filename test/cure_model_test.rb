require_relative 'test_helper'

class CureModelTest < Minitest::Test
  def setup
    @model = Lacquer::CureModel.new
    @engine = Lacquer::CureEngine.new(@model)
    @t0 = NOW
  end

  def test_reference_climate_speed_is_one
    assert_in_delta 1.0, @model.climate_speed(25, 80), 1e-9
  end

  def test_cold_dry_climate_slows_several_to_over_ten_times
    k_cold = @model.climate_speed(14, 52)
    k_warm = @model.climate_speed(27, 84)
    assert k_cold < 0.1, "干冷倍率应小于 0.1，实际 #{k_cold}"
    assert k_warm > 1.3
    # 同一层在干冷下的全干工时是理想条件的 1/k 倍，演示口径约 15 倍
    assert_in_delta 15.0, 1.0 / k_cold, 1.5
  end

  def test_low_humidity_stalls_cure
    assert_equal 0.0, @model.humidity_factor(40)
    b = @engine.project(@t0, 60, [[@t0, nil, 12.0, 40.0]])
    assert_nil b.hard_at
    assert_nil b.tack_free_at
    assert b.stalled
  end

  def test_thicker_layer_needs_more_equivalent_hours
    thin = @model.required_hours(:hard, 30)
    standard = @model.required_hours(:hard, 60)
    thick = @model.required_hours(:hard, 120)
    assert thin < standard
    assert standard < thick
    assert_in_delta 2.0**@model.thickness_exponent, thick / standard, 0.01
  end

  def test_constant_reference_climate_milestones_match_baseline
    layer = Lacquer::Layer.new(id: 'LYR-T', position: 1, thickness_um: 60,
                                temp_c: 25, rh: 80, applied_at: @t0)
    b = @engine.boundaries_for_layer(layer, [], @t0 + 1)
    assert_in_delta 4.0, Lacquer::TimeUtil.hours(@t0, b.tack_free_at), 0.01
    assert_in_delta 30.0, Lacquer::TimeUtil.hours(@t0, b.hard_at), 0.01
    assert_equal 'model', b.tack_source
    assert_equal 'model', b.hard_source
  end

  def test_cold_constant_climate_stretches_milestones
    layer = Lacquer::Layer.new(id: 'LYR-C', position: 1, thickness_um: 80,
                                temp_c: 16, rh: 58, applied_at: @t0)
    b = @engine.boundaries_for_layer(layer, [], @t0)
    k = @model.climate_speed(16, 58)
    assert_in_delta @model.required_hours(:tack_free, 80) / k,
                    Lacquer::TimeUtil.hours(@t0, b.tack_free_at), 0.05
    assert Lacquer::TimeUtil.hours(@t0, b.hard_at) > 200 # 厚层+阴冷：8 天量级
  end

  def test_changing_climate_accumulates_equivalent_hours
    # 前 10 小时干冷（几乎不干活），之后理想气候；全干时刻应明显晚于
    # “全程理想”的 30 小时
    segments = [
      [@t0, @t0 + 10 * 3600, 14.0, 52.0],
      [@t0 + 10 * 3600, nil, 25.0, 80.0]
    ]
    b = @engine.project(@t0, 60, segments)
    elapsed_hard = Lacquer::TimeUtil.hours(@t0, b.hard_at)
    assert elapsed_hard > 30 + 8, "干冷段应白白消耗时间，实际全干用时 #{elapsed_hard}"
    assert b.tack_free_at < b.hard_at
  end

  def test_forecast_tail_does_not_overwrite_recorded_application_climate
    reading_at = @t0 + 5 * 3600
    r = Lacquer::EnvironmentReading.new(at: reading_at, temp_c: 26, rh: 83, zone: 'z')
    segs = @engine.build_segments(@t0, 15.0, 55.0, [r], 'z')
    assert_equal 15.0, segs.first[2] # 上漆时气候保留为历史首段
    assert_equal reading_at, segs.first[1]

    extended = @engine.apply_forecast_tail(segs, Lacquer::ClimateProfile.constant(20, 70))
    assert_equal 15.0, extended[0][2]
    assert_equal 20.0, extended.last[2] # 预报只接管尾部
    assert_nil extended.last[1]
  end

  def test_master_check_overrides_model_boundary_and_calibrates_scale
    layer = Lacquer::Layer.new(id: 'LYR-O', position: 1, thickness_um: 60,
                               temp_c: 25, rh: 80, applied_at: @t0)
    # 模型预测表干在 +4h；师傅在 +8h 确认“不粘手”
    check_at = @t0 + 8 * 3600
    layer.add_check(Lacquer::CureCheck.new(stage: 'tack_free', at: check_at, checker: '王师傅'))

    scale = Lacquer::CureCalibrator.learn(layer, 'tack_free', check_at, @engine, [])
    assert_in_delta 2.0, scale, 0.05
    assert_in_delta 2.0, layer.cure_scale, 0.05

    b = @engine.boundaries_for_layer(layer, [], @t0 + 9)
    assert_equal check_at, b.tack_free_at
    assert_equal 'master_check', b.tack_source
    # 校准后模型表干预测也贴合实测
    assert_in_delta 8.0, Lacquer::TimeUtil.hours(@t0, b.tack_free_at), 0.01
  end

  def test_window_status_and_closing_soon
    layer = Lacquer::Layer.new(id: 'LYR-W', position: 1, thickness_um: 45,
                               temp_c: 25, rh: 80, applied_at: @t0 - 10 * 3600)
    b = @engine.boundaries_for_layer(layer, [], @t0)
    assert_equal :open, b.stage_at(@t0)
    assert b.window_hours > 14
    assert_equal :closed, b.stage_at(@t0 + 30 * 3600)
    # 全干时刻约在 @t0+11.5h；@t0+9h 时剩余约 2.5h → 临近关闭
    assert b.closing_soon?(@t0 + 9 * 3600)
    refute b.closing_soon?(@t0 + 1 * 3600)
  end

  def test_serialization_round_trip
    model = Lacquer::CureModel.new(temp_k: 0.12)
    h = model.to_h
    restored = Lacquer::CureModel.from_h(h)
    assert_in_delta 0.12, restored.temp_k, 1e-9
    assert_equal model.hard_ref_hours, restored.hard_ref_hours
  end
end
