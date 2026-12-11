# frozen_string_literal: true

require "minitest/autorun"
require "digest"
require_relative "../lib/appship"

class BadgerAssetsTest < Minitest::Test
  class FakeRunner < Appship::Runner
    attr_reader :compile_calls, :info_calls
    attr_accessor :original_records, :replacement_records, :info_error, :compile_error

    def initialize
      super
      @compile_calls = []
      @info_calls = []
    end

    def capture!(argv, **options)
      return "/tools/actool" if argv == ["xcrun", "--find", "actool"]
      return super unless argv[0, 3] == ["xcrun", "assetutil", "--info"]

      @info_calls << argv.last
      raise info_error if info_error

      records = argv.last.include?("/compiled/") ? replacement_records : original_records
      records.is_a?(String) ? records : JSON.generate(records)
    end

    def run!(argv, **options)
      return super unless argv[0, 2] == ["xcrun", "actool"]

      @compile_calls << argv
      raise compile_error if compile_error

      output = argv[argv.index("--compile") + 1]
      File.write(File.join(output, "Assets.car"), "complete rebuilt assets")
      File.write(File.join(output, "AppIcon60x60@2x.png"), "badged loose icon")
      true
    end
  end

  def setup
    @root = Dir.mktmpdir("appship-assets-test-")
    @resources = File.join(@root, "source", "Resources")
    @catalog = File.join(@resources, "AppIcon.xcassets")
    @icon_set = File.join(@catalog, "AppIcon.appiconset")
    @other_catalog = File.join(@resources, "Assets.xcassets")
    @app = File.join(@root, "Demo.app")
    [@icon_set, @other_catalog, @app].each { |dir| FileUtils.mkdir_p(dir) }
    File.write(File.join(@icon_set, "Icon.png"), "source icon")
    File.write(File.join(@app, "Assets.car"), "original complete assets")
    File.write(File.join(@app, "AppIcon60x60@2x.png"), "original loose icon")
    @runner = FakeRunner.new
    @runner.original_records = [
      { "SchemaVersion" => 2 },
      rendition("AppIcon", type: "Icon Image", digest: "old icon"),
      rendition("AlternateIcon", type: "Icon Image"),
      rendition("icon_main_tabbar_games_selected_off"),
      rendition("icon_main_tabbar_games_selected_off").merge("Appearance" => "dark"),
      rendition("icon_main_tabbar_games_selected_off").merge("Scale" => 3),
      rendition("AccentColor", type: "Color").merge("Color components" => [1, 0, 0, 1])
    ]
    @runner.replacement_records = Marshal.load(Marshal.dump(@runner.original_records))
    @runner.replacement_records[1]["SHA1Digest"] = "badged icon"
    @runner.replacement_records.each do |item|
      item["NameIdentifier"] = 999
      item["SizeOnDisk"] = 999
      item["Compression"] = "new compression"
    end
    @badge_png = Appship::Badger.method(:badge_png!)
    Appship::Badger.define_singleton_method(:badge_png!) do |png, *_args|
      File.write(png, "badged source copy")
      true
    end
  end

  def teardown
    Appship::Badger.define_singleton_method(:badge_png!, @badge_png)
    FileUtils.rm_rf(@root)
  end

  def rendition(name, type: "Image", digest: "same content")
    { "Name" => name, "AssetType" => type, "Idiom" => "universal", "Scale" => 2,
      "PixelWidth" => 48, "PixelHeight" => 48, "SHA1Digest" => digest }
  end

  def regenerate(assets = @catalog)
    result = nil
    capture_io do
      result = Appship::Badger.regenerate_assets_car!(@app, assets, "AppIcon", "DEBUG", "magick", "font", @runner)
    end
    result
  end

  def assert_original_untouched
    assert_equal "original complete assets", File.read(File.join(@app, "Assets.car"))
    assert_equal "original loose icon", File.read(File.join(@app, "AppIcon60x60@2x.png"))
    assert_equal "source icon", File.read(File.join(@icon_set, "Icon.png"))
    @runner.compile_calls.each do |argv|
      refute File.exist?(argv[argv.index("--compile") + 1]), "temporary compilation files must be cleaned up"
    end
  end

  def test_compiles_sibling_catalogs_and_preserves_source_files_and_alternate_icons
    assert regenerate
    argv = @runner.compile_calls.fetch(0)
    assert_equal %w[AppIcon.xcassets Assets.xcassets], argv.grep(/\.xcassets\z/).map { |path| File.basename(path) }.sort
    assert_includes argv, "--include-all-app-icons"
    assert_equal 2, @runner.info_calls.length
    assert_equal "complete rebuilt assets", File.read(File.join(@app, "Assets.car"))
    assert_equal "badged loose icon", File.read(File.join(@app, "AppIcon60x60@2x.png"))
    assert_equal "source icon", File.read(File.join(@icon_set, "Icon.png"))
    refute File.exist?(argv[argv.index("--compile") + 1])
  end

  def test_accepts_explicit_catalog_list_and_does_not_merge_equal_basenames
    remote = File.join(@root, "Shared", "Assets.xcassets")
    FileUtils.mkdir_p(remote)

    assert regenerate([@catalog, @other_catalog, remote])
    copied = @runner.compile_calls.first.grep(/\.xcassets\z/)
    assert_equal 3, copied.length
    assert_equal 3, copied.uniq.length
    assert_equal 2, copied.count { |path| File.basename(path) == "Assets.xcassets" }
  end

  def test_missing_home_resource_stops_before_any_replacement
    @runner.replacement_records.reject! { |item| item["Name"] == "icon_main_tabbar_games_selected_off" }
    error = assert_raises(Appship::Error) { regenerate }
    assert_includes error.message, "icon_main_tabbar_games_selected_off"
    assert_includes error.message, "未替换原 Assets.car"
    assert_original_untouched
  end

  def test_generated_packed_images_can_be_repacked_or_removed
    name = "ZZZZPackedAsset-3.1.0-gamut0"
    removed = "ZZZZPackedAsset-2.1.0-gamut0"
    packed = rendition(name, type: "PackedImage").merge("RenditionName" => name)
    @runner.original_records.push(packed, packed.merge("Name" => removed, "RenditionName" => removed))
    @runner.replacement_records << packed.merge("PixelWidth" => 64, "SHA1Digest" => "repacked")

    assert regenerate
    assert_equal "complete rebuilt assets", File.read(File.join(@app, "Assets.car"))
  end

  def test_packed_asset_prefix_does_not_exempt_real_resources
    [
      ["ZZZZPackedAsset-3.1.0-gamut0", "Image", "ZZZZPackedAsset-3.1.0-gamut0"],
      ["ZZZZPackedAsset-custom", "PackedImage", "ZZZZPackedAsset-custom"],
      ["ZZZZPackedAsset-2.1.0-gamut0", "PackedImage", "different_rendition"]
    ].each do |name, type, rendition_name|
      record = rendition(name, type: type).merge("RenditionName" => rendition_name)
      @runner.original_records << record
      error = assert_raises(Appship::Error) { regenerate }
      assert_includes error.message, name
      assert_original_untouched
      @runner.original_records.pop
    end
  end

  def test_missing_variant_or_alternate_icon_stops_even_when_names_remain
    [2, 4, 5].each do |index|
      entry = @runner.replacement_records.delete_at(index)
      assert_raises(Appship::Error) { regenerate }
      assert_original_untouched
      @runner.replacement_records.insert(index, entry)
    end
  end

  def test_changed_non_icon_image_or_color_is_not_allowed
    [[3, "SHA1Digest", "different image"], [6, "Color components", [0, 1, 0, 1]]].each do |index, key, value|
      old = @runner.replacement_records[index][key]
      @runner.replacement_records[index][key] = value
      assert_raises(Appship::Error) { regenerate }
      assert_original_untouched
      @runner.replacement_records[index][key] = old
    end
  end

  def test_unreadable_or_invalid_inventory_is_not_a_loose_icon_fallback
    name = "ZZZZPackedAsset-3.1.0-gamut0"
    packed_only = [rendition(name, type: "PackedImage").merge("RenditionName" => name)]
    [[], {}, "not json", [nil], [{ "AssetType" => "Image" }], packed_only].each do |records|
      @runner.replacement_records = records
      assert_raises(Appship::Error) { regenerate }
      assert_original_untouched
    end
    @runner.info_error = Appship::CommandError.new("assetutil failed")
    assert_raises(Appship::Error) { regenerate }
    assert_original_untouched
  end

  def test_invalid_catalog_path_is_reported
    assert_raises(Appship::ConfigurationError) { regenerate(File.join(@root, "missing.xcassets")) }
    assert_original_untouched
  end

  def test_does_not_badge_a_different_icon_set_if_requested_icon_is_missing
    FileUtils.mv(@icon_set, File.join(@catalog, "Unrelated.appiconset"))
    refute regenerate
    assert_empty @runner.compile_calls
    assert_equal "original complete assets", File.read(File.join(@app, "Assets.car"))
  end

  def test_failed_compile_leaves_assets_available_for_safe_loose_icon_fallback
    @runner.compile_error = Appship::CommandError.new("actool failed")
    refute regenerate
    assert_original_untouched
  end

  def test_no_catalog_uses_existing_loose_icon_fallback_without_compiling
    refute regenerate(nil)
    assert_empty @runner.compile_calls
    assert_original_untouched
  end

  def test_failed_integrity_check_leaves_original_ipa_byte_for_byte_unchanged
    payload = File.join(@root, "input", "Payload")
    FileUtils.mkdir_p(payload)
    FileUtils.cp_r(@app, payload)
    ipa = File.join(@root, "Demo.ipa")
    Appship::Ipa.zip_directory!(File.dirname(payload), ipa, @runner)
    checksum = Digest::SHA256.file(ipa).hexdigest
    @runner.replacement_records.reject! { |item| item["Name"] == "icon_main_tabbar_games_selected_off" }
    original_apply = Appship::Badger.method(:apply!)
    Appship::Badger.define_singleton_method(:apply!) do |app, assets:, app_icon:, text:, runner:|
      regenerate_assets_car!(app, assets, app_icon, text, "magick", "font", runner)
    end

    capture_io do
      assert_raises(Appship::Error) do
        Appship::Ipa.apply_badge!(ipa, assets: @catalog, app_icon: "AppIcon", text: "DEBUG", runner: @runner)
      end
    end
    assert_equal checksum, Digest::SHA256.file(ipa).hexdigest
    assert_original_untouched
  ensure
    Appship::Badger.define_singleton_method(:apply!, original_apply) if original_apply
  end
end
