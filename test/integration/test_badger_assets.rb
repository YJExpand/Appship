# frozen_string_literal: true

# macOS + Xcode + ImageMagick: ruby -Ilib test/integration/test_badger_assets.rb
require "minitest/autorun"
require "digest"
require_relative "../../lib/appship"

class BadgerAssetsIntegrationTest < Minitest::Test
  def test_real_actool_preserves_home_images_variants_colors_and_alternate_icons
    skip "requires macOS, Xcode and ImageMagick" unless RUBY_PLATFORM.include?("darwin") && Appship::Badger.imagemagick_command

    Dir.mktmpdir("appship-real-assets-") do |root|
      runner = Appship::Runner.new
      catalog = File.join(root, "AppIcon.xcassets")
      other_catalog = File.join(root, "Assets.xcassets")
      write_json(File.join(catalog, "Contents.json"), { info: { author: "xcode", version: 1 } })
      write_json(File.join(other_catalog, "Contents.json"), { info: { author: "xcode", version: 1 } })
      magick = Appship::Badger.imagemagick_command
      icon = File.join(catalog, "AppIcon.appiconset", "Icon.png")
      %w[AppIcon AlternateIcon].each do |name|
        dir = File.join(catalog, "#{name}.appiconset")
        write_json(File.join(dir, "Contents.json"), {
          images: [{ filename: "Icon.png", idiom: "universal", platform: "ios", size: "1024x1024" }],
          info: { author: "xcode", version: 1 }
        })
        runner.run!([magick, "-size", "1024x1024", "xc:blue", File.join(dir, "Icon.png")])
      end
      names = (1..9).map { |number| "icon_main_tabbar_#{number}" }
      names.each do |name|
        dir = File.join(other_catalog, "#{name}.imageset")
        images = [
          { filename: "normal.png", idiom: "universal", scale: "2x" },
          { filename: "dark.png", idiom: "universal", scale: "2x", appearances: [{ appearance: "luminosity", value: "dark" }] },
          { filename: "large.png", idiom: "universal", scale: "3x" }
        ]
        write_json(File.join(dir, "Contents.json"), { images: images, info: { author: "xcode", version: 1 } })
        %w[normal.png dark.png large.png].zip(%w[red black green]).each do |file, color|
          runner.run!([magick, "-size", file == "large.png" ? "72x72" : "48x48", "xc:#{color}", File.join(dir, file)])
        end
      end
      write_json(File.join(other_catalog, "AccentColor.colorset", "Contents.json"), {
        colors: [{ idiom: "universal", color: { "color-space" => "srgb", components: { red: "1.000", green: "0.000", blue: "0.000", alpha: "1.000" } } }],
        info: { author: "xcode", version: 1 }
      })
      app = File.join(root, "Demo.app")
      FileUtils.mkdir_p(app)
      runner.run!(["xcrun", "actool", "--output-format", "human-readable-text", "--app-icon", "AppIcon", "--include-all-app-icons",
                   "--compile", app, "--platform", "iphoneos", "--minimum-deployment-target", "13.0",
                   "--target-device", "iphone", "--target-device", "ipad", "--compress-pngs",
                   "--output-partial-info-plist", File.join(root, "partial.plist"), catalog, other_catalog])
      original = inventory(app, runner)
      source_hash = Digest::SHA256.file(icon).hexdigest

      assert Appship::Badger.regenerate_assets_car!(app, catalog, "AppIcon", "DEBUG", magick, Appship::Badger.resolve_font, runner)
      badged = inventory(app, runner)
      names.each do |name|
        before = original.select { |item| item["Name"] == name }
        after = badged.select { |item| item["Name"] == name }
        assert_equal 3, before.length
        assert_equal before.map { |item| item["SHA1Digest"] }.sort, after.map { |item| item["SHA1Digest"] }.sort
      end
      %w[AlternateIcon AccentColor].each do |name|
        assert_equal original.select { |item| item["Name"] == name }, badged.select { |item| item["Name"] == name }
      end
      original_icon = original.find { |item| item["Name"] == "AppIcon" && item["AssetType"] == "Icon Image" }
      badged_icon = badged.find { |item| item["Name"] == "AppIcon" && item["AssetType"] == "Icon Image" }
      refute_equal original_icon["SHA1Digest"], badged_icon["SHA1Digest"]
      assert_equal source_hash, Digest::SHA256.file(icon).hexdigest

      # 复现旧流程：只有图标目录参与重编时，必须拒绝覆盖完整资源库。
      FileUtils.mkdir_p(File.join(root, "elsewhere"))
      FileUtils.mv(other_catalog, File.join(root, "elsewhere", "Assets.xcassets"))
      car = File.join(app, "Assets.car")
      car_hash = Digest::SHA256.file(car).hexdigest
      error = assert_raises(Appship::Error) do
        Appship::Badger.regenerate_assets_car!(app, catalog, "AppIcon", "DEBUG", magick, Appship::Badger.resolve_font, runner)
      end
      assert_includes error.message, "icon_main_tabbar_"
      assert_equal car_hash, Digest::SHA256.file(car).hexdigest
    end
  end

  def write_json(path, contents)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.generate(contents))
  end

  def inventory(app, runner)
    JSON.parse(runner.capture!(["xcrun", "assetutil", "--info", File.join(app, "Assets.car")]))
        .select { |item| item["AssetType"] }
        .map { |item| item.reject { |key, _| %w[NameIdentifier SizeOnDisk Compression].include?(key) } }
  end
end
