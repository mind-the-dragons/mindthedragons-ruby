# frozen_string_literal: true

# The filters, run against the lists of cases that every Hatchling and the ingest service share.
require_relative "helper"

class TheModelOnTheCall < Minitest::Test
  def test_the_model_an_app_names_on_the_call_goes_first
    [["gpt-6.3-astra", "gpt-6.3-astra"], [" ", "written"], [5, "written"], ["x" * 2000, "written"]].each do |model, want|
      assert_equal want, MindTheDragons::Observe.model_said({ "_meta" => { "x-codex-turn-metadata" => { "model" => model } } }, "written")
    end
    [{}, { "_meta" => "text" }, { "_meta" => { "x-codex-turn-metadata" => "text" } }].each do |params|
      assert_equal "written", MindTheDragons::Observe.model_said(params, "written")
    end
  end
end

class SharedCases < Minitest::Test
  F = MindTheDragons::Filters

  def check(file, want_of = ->(one) { one["want"] })
    list = Cases.of(file)
    assert_operator list.length, :>, 10
    wrong = list.reject { |one| yield(one) == want_of.call(one) }.map { |one| [one, yield(one)] }
    assert_equal [], wrong, "#{wrong.length} of #{list.length} cases in #{file}"
  end

  def test_values
    check("safe-value-cases.json") { |one| F.safe_value(one["name"], one["parts"].join) }
  end

  def test_reasons
    check("safe-reason-cases.json") { |one| F.safe_reason(one["parts"].join) }
  end

  def test_plain_ids
    check("plain-id-cases.json") { |one| F.plain_id?(one["parts"].join) }
  end

  def test_model_names
    check("model-name-cases.json") { |one| F.model_name(one["parts"].join) }
  end

  def test_addresses
    check("address-cases.json", ->(one) { one["sent"] }) { |one| F.public_address(one["seen"]) || "" }
  end
end

class OtherFilters < Minitest::Test
  F = MindTheDragons::Filters

  def test_private_names
    %w[password accessToken api_key apiKey email_address userEmail auth sessionId pin].each { |name| assert F.private_name?(name), name }
    %w[start_date limit project query monkey_count topic].each { |name| refute F.private_name?(name), name }
  end

  def test_values_that_are_not_text
    assert_equal "50", F.safe_value("limit", 50)
    assert_equal "1", F.safe_value("limit", 1.0)
    assert_equal "true", F.safe_value("flag", true)
    assert_nil F.safe_value("list", [1, 2])
    assert_nil F.safe_value("thing", { "a" => 1 })
    assert_nil F.safe_value("nothing", nil)
    # Text that is not valid text is never sent.
    assert_nil F.safe_value("note", "abc\xFF".dup.force_encoding("UTF-8"))
  end

  def test_numbers_are_written_the_way_javascript_writes_them
    { 1.0 => "1", 0.1 => "0.1", 1.5 => "1.5", -2.25 => "-2.25", 1e21 => "1e+21", 1.5e21 => "1.5e+21", 1e-7 => "1e-7", 0.00001 => "0.00001",
      123456789.125 => "123456789.125", 1e20 => "100000000000000000000", 2.5e-9 => "2.5e-9", 50.5 => "50.5", 12 => "12" }.each do |number, text|
      assert_equal text, F.number_text(number)
    end
  end

  def test_likes
    [1, "1", true, " 1 ", 1.0].each { |yes| assert_equal "yes", F.like_answer(yes) }
    [0, "0", false].each { |no| assert_equal "no", F.like_answer(no) }
    [nil, "", "yes", 2, -1, 0.5, {}, [1], "1" * 9, "maybe, ask dana@example.com"].each { |other| assert_nil F.like_answer(other) }
  end

  def test_new_users
    call = Time.utc(2026, 12, 9, 12, 0, 0)
    at = call.to_f * 1000
    assert_equal true, F.new_user?({ "user" => "u", "user_created" => call - 3 * 3600 }, at)
    assert_equal false, F.new_user?({ "user_created" => call - 3 * 86_400 }, at)
    assert_equal true, F.new_user?({ "userCreatedAt" => "2026-12-09T05:03:57Z" }, at)
    assert_equal true, F.new_user?({ "user_created" => "2026-12-09 05:03:57" }, at)
    assert_equal true, F.new_user?({ "user_created" => "Wed, 09 Dec 2026 05:03:57 GMT" }, at)
    assert_equal false, F.new_user?({ "user_created" => "2026-12-01 05:03:57.123456+00" }, at)
    assert_equal true, F.new_user?({ "user_created" => (at / 1000).to_i - 60 }, at)
    assert_equal true, F.new_user?({ "user_created" => at - 60_000 }, at)
    # A date with no time of day, a date in the future, and nothing at all say nothing.
    assert_nil F.new_user?({ "user_created" => "2026-12-09" }, at)
    assert_nil F.new_user?({ "user_created" => call + 3600 }, at)
    assert_nil F.new_user?({ "user" => "u" }, at)
    assert_nil F.new_user?(nil, at)
  end
end
