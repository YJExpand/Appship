# frozen_string_literal: true

module Appship
  module Badger
    module_function

    def imagemagick_command
      Runner.which("magick") || Runner.which("convert")
    end

    def homebrew_command
      Runner.which("brew") || %w[/opt/homebrew/bin/brew /usr/local/bin/brew].find do |path|
        File.file?(path) && File.executable?(path)
      end
    end

    def ensure_imagemagick!(runner: Runner.new)
      existing = imagemagick_command
      return existing if existing

      brew = homebrew_command
      unless brew
        puts "⚙️ 未找到 Homebrew，正在下载并运行官方安装器..."
        puts "   如需确认或管理员密码，请按安装器提示操作。"
        Tempfile.create(["appship-homebrew-", ".sh"]) do |installer|
          curl = Runner.which("curl") || "/usr/bin/curl"
          runner.run!([curl, "--fail", "--show-error", "--location", "--proto", "=https", "--proto-redir", "=https",
                       "--connect-timeout", "15", "--max-time", "120", "--output", installer.path,
                       "https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh"])
          runner.run_interactive!(["/bin/bash", installer.path])
        end
        brew = homebrew_command
        raise ConfigurationError, "Homebrew 安装结束后仍未找到 brew" unless brew
      end

      # 安装器不会更新当前 Ruby 进程的 PATH；不写入用户的 shell 配置。
      bin = File.dirname(brew)
      ENV["PATH"] = ([bin] + ENV.fetch("PATH", "").split(File::PATH_SEPARATOR)).uniq.join(File::PATH_SEPARATOR)
      existing = imagemagick_command
      return existing if existing

      puts "⚙️ ImageMagick 未安装，正在执行 brew install imagemagick..."
      runner.run_interactive!([brew, "install", "imagemagick"])
      installed = imagemagick_command
      raise ConfigurationError, "安装命令结束后仍未找到 magick 或 convert" unless installed

      puts "✅ ImageMagick 已就绪"
      installed
    rescue Error => e
      raise ConfigurationError, "图标角标依赖自动安装失败：#{e.message}\n请检查网络或安装权限后重试。"
    end

    def apply!(app, assets:, app_icon:, text:, runner: Runner.new)
      raise ConfigurationError, ".app 不存在: #{app}" unless File.directory?(app)

      magick = ensure_imagemagick!(runner: runner)
      runner.require_command!("xcrun", "需要安装 Xcode")

      font = resolve_font
      raise ConfigurationError, "未找到可用字体文件，无法生成图标角标" unless font

      label = text.to_s.strip
      raise ConfigurationError, "角标文字不能为空" if label.empty?

      modified = regenerate_assets_car!(app, assets, app_icon || "AppIcon", label, magick, font, runner)
      modified ||= badge_loose_icons!(app, label, magick, font, runner)
      raise Error, "未能修改 AppIcon" unless modified

      resign!(app, runner)
      puts "✅ 已添加 #{label} 图标角标并重新签名"
      true
    end

    def regenerate_assets_car!(app, assets, app_icon, text, magick, font, runner)
      return false if Array(assets).empty? || !File.file?(File.join(app, "Assets.car"))

      catalogs = asset_catalogs(assets)
      runner.capture!(["xcrun", "--find", "actool"])

      root = Dir.mktmpdir("appship-assets-")
      begin
        # 同一 App 的多个资源目录会合并为一个 Assets.car，不能只编译图标目录。
        copied_catalogs = catalogs.each_with_index.map do |catalog, index|
          parent = File.join(root, "catalogs", index.to_s)
          FileUtils.mkdir_p(parent)
          copy = File.join(parent, File.basename(catalog))
          FileUtils.cp_r(catalog, copy)
          copy
        end
        icon_set = copied_catalogs.filter_map { |catalog| locate_icon_set(catalog, app_icon) }.first
        return false unless icon_set

        count = 0
        Dir[File.join(icon_set, "*.png")].each do |png|
          count += 1 if badge_png!(png, text, magick, font, root)
        end
        return false if count.zero?

        compiled = File.join(root, "compiled")
        FileUtils.mkdir_p(compiled)
        partial = File.join(root, "partial.plist")
        runner.run!(["xcrun", "actool", "--output-format", "human-readable-text", "--app-icon", app_icon,
                     "--include-all-app-icons",
                     "--compile", compiled, "--platform", "iphoneos", "--minimum-deployment-target", "13.0",
                     "--target-device", "iphone", "--target-device", "ipad", "--compress-pngs",
                     "--output-partial-info-plist", partial, *copied_catalogs])
        replacement = File.join(compiled, "Assets.car")
        return false unless File.file?(replacement)

        original = File.join(app, "Assets.car")
        verify_assets_preserved!(original, replacement, app_icon, runner)
        FileUtils.cp(replacement, original)
        Dir[File.join(compiled, "AppIcon*.png")].each do |png|
          FileUtils.cp(png, app)
        end
        puts "   ✅ Assets.car 已重新编译并校验资源完整性（#{catalogs.length} 个资源目录，#{count} 个图标尺寸）"
        true
      rescue CommandError
        puts "   ⚠️ Assets.car 重编失败，将尝试处理 IPA 内的松散图标"
        false
      ensure
        FileUtils.rm_rf(root)
      end
    end

    def asset_catalogs(assets)
      Array(assets).flat_map do |path|
        catalog = File.expand_path(path)
        unless File.directory?(catalog) && File.extname(catalog) == ".xcassets"
          raise ConfigurationError, "资源目录不存在或不是 .xcassets: #{catalog}"
        end

        [catalog] + Dir[File.join(File.dirname(catalog), "*.xcassets")].select { |sibling| File.directory?(sibling) }
      end.uniq.sort
    end

    def verify_assets_preserved!(original, replacement, app_icon, runner)
      before = asset_renditions!(original, app_icon, runner)
      after = asset_renditions!(replacement, app_icon, runner)
      missing = before - after
      return if missing.empty?

      names = missing.map { |item| item["Name"] }.uniq
      raise Error, "角标重编导致资源缺失或变化: #{names.first(10).join(', ')}（共 #{names.length} 项）。\n" \
                   "已停止打包，未替换原 Assets.car。请通过 assets 配置提供该 App 的全部资源目录，或选择不添加 Badge。"
    end

    def asset_renditions!(path, app_icon, runner)
      records = JSON.parse(runner.capture!(["xcrun", "assetutil", "--info", path]))
      unless records.is_a?(Array) && records.all? { |item| item.is_a?(Hash) }
        raise Error, "assetutil 返回的资源清单格式无效"
      end
      renditions = records.select { |item| item.key?("AssetType") }
      renditions.reject! do |item|
        # Xcode 重排内部图集时会改变这些合成条目，真实资源仍逐项校验。
        name = item["Name"]
        item["AssetType"] == "PackedImage" && name == item["RenditionName"] &&
          /\AZZZZPackedAsset-\d+\.\d+\.\d+-gamut\d+\z/.match?(name.to_s)
      end
      if renditions.empty? || renditions.any? { |item| item["Name"].to_s.empty? }
        raise Error, "assetutil 没有返回可校验的完整资源清单"
      end

      renditions.map do |item|
        item.reject do |key, _value|
          # 编译可改变内部编号和压缩大小；仅主图标允许内容摘要变化。
          %w[NameIdentifier SizeOnDisk Compression].include?(key) ||
            (item["Name"] == app_icon && ["Icon Image", "MultiSized Image"].include?(item["AssetType"]) && key == "SHA1Digest")
        end
      end
    rescue Error, JSON::ParserError => e
      raise Error, "无法校验 Assets.car 资源完整性，已停止打包，未替换原资源: #{e.message}"
    end

    def badge_loose_icons!(app, text, magick, font, runner)
      work = Dir.mktmpdir("appship-icon-")
      count = 0
      Dir[File.join(app, "**", "AppIcon*.png")].each do |png|
        count += 1 if badge_png!(png, text, magick, font, work)
      end
      puts "   ℹ️ 已处理 #{count} 个松散 AppIcon PNG" if count.positive?
      count.positive?
    ensure
      FileUtils.rm_rf(work) if work
    end

    def locate_icon_set(catalog, app_icon)
      candidate = File.join(catalog, "#{app_icon}.appiconset")
      return candidate if File.directory?(candidate)

      Dir[File.join(catalog, "**", "*.appiconset")].find { |path| File.basename(path) == "#{app_icon}.appiconset" }
    end

    def badge_png!(png, text, magick, font, work)
      FileUtils.mkdir_p(work)
      normalized = File.join(work, "normalized-#{Process.pid}-#{File.basename(png)}")
      label = File.join(work, "label-#{Process.pid}-#{File.basename(png)}")
      rotated = File.join(work, "rotated-#{Process.pid}-#{File.basename(png)}")

      # pngcrush 不是所有 Xcode 环境都提供；ImageMagick 可直接处理普通 PNG。
      FileUtils.cp(png, normalized)
      dimension_output, dimension_status = Open3.capture2(magick, "-format", "%w %h", normalized, "info:")
      return false unless dimension_status.success?
      dimensions = dimension_output.split.map(&:to_i)
      image_width = dimensions[0]
      return false unless image_width && image_width.positive?

      band_width = [(image_width * 0.60).to_i, 1].max
      band_height = [(image_width * 0.16).to_i, 1].max
      point_size = [(image_width * 0.10).to_i, 8].max
      debug_x = (image_width * 0.60).to_i
      debug_y = -(band_height * 0.8).to_i

      unless system(magick, "-background", "#4CAF50", "-size", "#{band_width}x#{band_height}", "-pointsize", point_size.to_s,
                    "-fill", "white", "-font", font, "-gravity", "center", "caption:#{text}", label,
                    out: File::NULL, err: File::NULL)
        return false
      end
      unless system(magick, "-background", "none", label, "-rotate", "45", rotated,
                    out: File::NULL, err: File::NULL)
        return false
      end
      unless system(magick, normalized, rotated, "-geometry", "+#{debug_x}+#{debug_y}", "-composite", "-alpha", "remove", png,
                    out: File::NULL, err: File::NULL)
        return false
      end
      true
    ensure
      [normalized, label, rotated].compact.each { |file| FileUtils.rm_f(file) }
    end

    def resolve_font
      candidates = [
        "/System/Library/Fonts/Supplemental/Arial Bold.ttf",
        "/System/Library/Fonts/HelveticaNeue.ttc",
        "/System/Library/Fonts/Helvetica.ttc",
        "/System/Library/Fonts/SFNS.ttf",
        "/Library/Fonts/Arial.ttf"
      ]
      candidates.find { |file| File.file?(file) }
    end

    def resign!(app, runner)
      codesign_stdout, codesign_stderr, codesign_status = Open3.capture3("codesign", "-dvv", app)
      unless codesign_status.success?
        raise CommandError, "无法读取 App 签名信息: #{codesign_stderr}"
      end
      authority = (codesign_stdout + codesign_stderr).lines.find { |line| line.start_with?("Authority=") }&.split("=", 2)&.last&.strip
      identities = runner.capture!(["security", "find-identity", "-v", "-p", "codesigning"]).lines.filter_map do |line|
        match = line.match(/([0-9A-F]{40})\s+"([^"]+)"/)
        match && { sha: match[1], name: match[2] }
      end
      identity = identities.find { |item| authority && item[:name].include?(authority) } || identities.first
      raise ConfigurationError, "找不到可用的代码签名身份，无法重新签名" unless identity

      puts "   🔏 重新签名: #{identity[:name]}"
      entitlements = File.join(Dir.mktmpdir("appship-entitlements-"), "entitlements.plist")
      begin
        stdout, _stderr, status = Open3.capture3("codesign", "-d", "--entitlements", ":-", app)
        File.write(entitlements, stdout) if status.success? && !stdout.strip.empty?

        nested = Dir[File.join(app, "Frameworks", "*")] + Dir[File.join(app, "PlugIns", "*")]
        nested.select! { |path| File.file?(path) || File.directory?(path) }
        nested.sort_by { |path| -path.count(File::SEPARATOR) }.each do |path|
          runner.run!(["codesign", "--force", "--sign", identity[:sha], "--timestamp=none", path])
        end

        args = ["codesign", "--force", "--sign", identity[:sha], "--timestamp=none"]
        args += ["--entitlements", entitlements] if File.file?(entitlements) && !File.zero?(entitlements)
        args << app
        runner.run!(args)
        runner.run!(["codesign", "--verify", "--deep", "--strict", app])
      ensure
        FileUtils.rm_rf(File.dirname(entitlements))
      end
    end
  end
end
