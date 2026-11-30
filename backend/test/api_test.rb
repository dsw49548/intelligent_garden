require 'tmpdir'
require 'fileutils'

ENV['APP_ENV'] = 'test'
ENV['DB_PATH'] = File.join(Dir.tmpdir, "garden_test_#{Process.pid}.sqlite3")
ENV['TREFLE_TOKEN'] = 'test'

require_relative '../app'
require 'minitest/autorun'
require 'rack/test'

Minitest.after_run do
  DB.disconnect
  FileUtils.rm_f([DB_PATH, "#{DB_PATH}-wal", "#{DB_PATH}-shm"])
end

class ApiTest < Minitest::Test
  include Rack::Test::Methods

  def app
    Sinatra::Application
  end

  def setup
    DB.tables.each { |table| DB[table].delete }

    user_a = DB[:users].insert(username: 'anna', password_digest: BCrypt::Password.create('secret123'), created_at: now)
    user_b = DB[:users].insert(username: 'bob', password_digest: 'x', created_at: now)
    DB[:sessions].insert(token: 'token_a', user_id: user_a, created_at: now)
    DB[:sessions].insert(token: 'token_b', user_id: user_b, created_at: now)

    @plant_id = DB[:plants].insert(DEFAULT_THRESHOLDS.transform_keys(&:to_sym).merge(
      user_id: user_a, name: 'Basil', device_id: 'esp32-test', created_at: now
    ))
    @measurement = {
      device_id: 'esp32-test', measured_at: now,
      soil_moisture: 45, air_temp_c: 21.5, air_humidity: 50.0, light_lux: 1200
    }

    header 'Content-Type', 'application/json'
    header 'Authorization', 'Bearer token_a'
  end

  # accounts

  def test_register
    post '/api/register', { username: 'celina', password: 'secret123' }.to_json
    assert_equal 201, last_response.status
    assert_equal 'celina', JSON.parse(last_response.body)['user']['username']
    assert_equal 1, DB[:users].where(username: 'celina').count
  end

  def test_register_taken_username
    post '/api/register', { username: 'anna', password: 'secret123' }.to_json
    assert_equal 409, last_response.status
    assert_equal 1, DB[:users].where(username: 'anna').count
  end

  def test_login
    post '/api/login', { username: 'anna', password: 'secret123' }.to_json
    assert_equal 200, last_response.status
    token = JSON.parse(last_response.body)['token']
    assert_equal 1, DB[:sessions].where(token: token).count
  end

  def test_login_wrong_password
    post '/api/login', { username: 'anna', password: 'wrong123' }.to_json
    assert_equal 401, last_response.status
  end

  def test_request_without_token
    header 'Authorization', nil
    get '/api/plants'
    assert_equal 401, last_response.status
  end

  def test_logout_removes_own_token
    post '/api/logout'
    assert_equal 200, last_response.status
    get '/api/plants'
    assert_equal 401, last_response.status
  end

  def test_logout_keeps_other_token_of_same_user
    user_id = DB[:users].where(username: 'anna').get(:id)
    DB[:sessions].insert(token: 'token_a2', user_id: user_id, created_at: now)
    post '/api/logout'
    header 'Authorization', 'Bearer token_a2'
    get '/api/plants'
    assert_equal 200, last_response.status
  end

  # access control

  def test_other_user_cannot_read_plant
    header 'Authorization', 'Bearer token_b'
    get "/api/plants/#{@plant_id}"
    assert_equal 404, last_response.status
  end

  def test_other_user_cannot_update_plant
    header 'Authorization', 'Bearer token_b'
    put "/api/plants/#{@plant_id}", { name: 'Stolen' }.to_json
    assert_equal 404, last_response.status
    assert_equal 'Basil', DB[:plants].where(id: @plant_id).get(:name)
  end

  def test_other_user_cannot_delete_plant
    header 'Authorization', 'Bearer token_b'
    delete "/api/plants/#{@plant_id}"
    assert_equal 404, last_response.status
    assert_equal 1, DB[:plants].where(id: @plant_id).count
  end

  def test_other_user_cannot_water_plant
    header 'Authorization', 'Bearer token_b'
    post "/api/plants/#{@plant_id}/water"
    assert_equal 404, last_response.status
    assert_equal false, DB[:plants].where(id: @plant_id).get(:water_now)
  end

  # validation

  def test_pump_time_out_of_range
    [499, 10001, 15000].each do |ms|
      put "/api/plants/#{@plant_id}", { pump_ms: ms }.to_json
      assert_equal 400, last_response.status
    end
  end

  def test_pump_time_range_limits
    [500, 10000].each do |ms|
      put "/api/plants/#{@plant_id}", { pump_ms: ms }.to_json
      assert_equal 200, last_response.status
    end
  end

  def test_soak_time_out_of_range
    [9, 601].each do |s|
      put "/api/plants/#{@plant_id}", { soak_s: s }.to_json
      assert_equal 400, last_response.status
    end
  end

  def test_threshold_min_above_max
    put "/api/plants/#{@plant_id}", { soil_min: 80, soil_max: 20 }.to_json
    assert_equal 400, last_response.status
  end

  def test_threshold_out_of_scale
    [{ soil_max: 101 }, { soil_min: -1 }, { hum_max: 101 }, { hum_min: -1 }, { light_min: -1 }].each do |thresholds|
      put "/api/plants/#{@plant_id}", thresholds.to_json
      assert_equal 400, last_response.status
    end
  end

  def test_measurement_missing_field
    post '/api/measurements', @measurement.except(:soil_moisture).to_json
    assert_equal 400, last_response.status
  end

  def test_measurement_negative_lux
    post '/api/measurements', @measurement.merge(light_lux: -1).to_json
    assert_equal 400, last_response.status
  end

  # measurements

  def test_measurement_from_unpaired_device
    post '/api/measurements', @measurement.merge(device_id: 'unknown').to_json
    assert_equal 404, last_response.status
  end

  def test_measurement_for_unknown_plant
    post '/api/measurements', @measurement.except(:device_id).merge(plant_id: @plant_id + 1).to_json
    assert_equal 404, last_response.status
  end

  def test_measurement_is_saved
    post '/api/measurements', @measurement.to_json
    assert_equal 201, last_response.status
    record = DB[:measurements].where(plant_id: @plant_id).first
    assert_equal 45, record[:soil_moisture]
    assert_equal 1200, record[:light_lux]
  end

  # daily water limit

  def test_watering_rejected_when_limit_reached
    # 33334 ms * 6 ml/s = 200 ml
    [20000, 13334].each do |ms|
      DB[:waterings].insert(plant_id: @plant_id, started_at: now, duration_ms: ms, trigger: 'auto', result: 'ok', created_at: now)
    end
    post "/api/plants/#{@plant_id}/water"
    assert_equal 409, last_response.status
    assert_equal 'daily water limit reached', JSON.parse(last_response.body)['error']
  end

  def test_water_left
    DB[:waterings].insert(plant_id: @plant_id, started_at: now, duration_ms: 10000, trigger: 'auto', result: 'ok', created_at: now)
    get "/api/plants/#{@plant_id}/waterings"
    # 200 ml - 10 s * 6 ml/s
    assert_equal 140, JSON.parse(last_response.body)['water_left_ml']
  end

  def test_old_waterings_do_not_count
    old = (Time.now.utc - 25 * 3600).iso8601
    DB[:waterings].insert(plant_id: @plant_id, started_at: old, duration_ms: 40000, trigger: 'auto', result: 'ok', created_at: old)
    assert_equal 200, water_left_ml(@plant_id)
    post "/api/plants/#{@plant_id}/water"
    assert_equal 202, last_response.status
  end

  # water_now

  def test_water_now_is_sent_only_once
    post "/api/plants/#{@plant_id}/water"
    assert_equal 202, last_response.status

    post '/api/measurements', @measurement.to_json
    assert_equal true, JSON.parse(last_response.body)['device']['water_now']

    post '/api/measurements', @measurement.to_json
    assert_equal false, JSON.parse(last_response.body)['device']['water_now']
  end

  # drying rate

  def test_drying_rate_counts_only_drops
    hours = [
      { hour: '2026-01-01T10', soil: 60.0 },
      { hour: '2026-01-01T11', soil: 58.0 },
      { hour: '2026-01-01T12', soil: 65.0 },
      { hour: '2026-01-01T13', soil: 61.0 }
    ]
    assert_equal 3.0, drying_rate(hours)
  end

  def test_drying_rate_skips_gaps
    hours = [
      { hour: '2026-01-01T10', soil: 60.0 },
      { hour: '2026-01-01T11', soil: 58.0 },
      { hour: '2026-01-01T14', soil: 40.0 }
    ]
    assert_equal 2.0, drying_rate(hours)
  end

  def test_drying_rate_without_drops
    hours = [
      { hour: '2026-01-01T10', soil: 50.0 },
      { hour: '2026-01-01T11', soil: 55.0 }
    ]
    assert_nil drying_rate(hours)
  end

  # Trefle

  def test_recommendations_for_tomato
    growth = {
      'soil_humidity' => 6, 'atmospheric_humidity' => 5, 'light' => 8,
      'minimum_temperature' => { 'deg_c' => 10 }, 'maximum_temperature' => { 'deg_c' => 30 }
    }
    expected = {
      'soil_min' => 50, 'soil_max' => 70,
      'temp_min' => 10, 'temp_max' => 30,
      'hum_min' => 40, 'hum_max' => 60,
      'light_min' => 8000, 'light_max' => 16000
    }
    assert_equal expected, map_recommendations('data' => { 'main_species' => { 'growth' => growth } })
  end

  def test_default_thresholds_for_empty_growth
    growth = {
      'soil_humidity' => nil, 'atmospheric_humidity' => nil, 'light' => nil,
      'minimum_temperature' => { 'deg_c' => nil }, 'maximum_temperature' => { 'deg_c' => nil }
    }
    assert_equal DEFAULT_THRESHOLDS, map_recommendations('data' => { 'main_species' => { 'growth' => growth } })
  end

  def test_plant_details
    data = {
      'id' => 1, 'common_name' => 'Tomato', 'scientific_name' => 'Solanum lycopersicum',
      'family' => { 'name' => 'Solanaceae' }, 'genus' => { 'name' => 'Solanum' }, 'image_url' => nil,
      'main_species' => { 'distribution' => { 'native' => ['Peru', 'Ecuador'] } }
    }
    expected = {
      id: 1, common_name: 'Tomato', scientific_name: 'Solanum lycopersicum',
      family: 'Solanaceae', genus: 'Solanum', native_to: 'Peru, Ecuador'
    }
    assert_equal expected, map_plant_details('data' => data)
  end
end
