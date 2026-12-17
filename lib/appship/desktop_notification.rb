# frozen_string_literal: true

module Appship
  module DesktopNotification
    OSASCRIPT = "/usr/bin/osascript"
    SCRIPT = <<~APPLESCRIPT.freeze
      on run argv
        display notification (item 2 of argv) with title (item 1 of argv)
      end run
    APPLESCRIPT
    PLATFORMS = { "pgyer" => "蒲公英", "fir" => "fir.im", "fir.im" => "fir.im" }.freeze

    module_function

    def available?
      RUBY_PLATFORM.include?("darwin") && File.executable?(OSASCRIPT)
    end

    def publish(provider:, options:, values: nil, runner: Runner.new)
      return unless available?

      platform = PLATFORMS[provider.to_s.downcase]
      return unless platform

      title = values ? "Appship · 发布成功" : "Appship · 发布失败"
      values ||= failure_values(options)
      name = values[:name].to_s.strip
      version = values[:version_info].to_s.strip
      body = "#{name.empty? ? '未知应用' : name} · #{version.empty? ? '版本未知' : version} · #{platform}"
      runner.capture!([OSASCRIPT, "-e", SCRIPT, "--", title, body])
    rescue StandardError => e
      warn "⚠️ macOS 通知未能发送（#{e.class}）"
    end

    def failure_values(options)
      file = options[:file]
      info = file ? Ipa.info(file) : {}
      {
        name: info["CFBundleDisplayName"] || info["CFBundleName"] || options[:ipa_name] ||
          (File.basename(file, File.extname(file)) if file) || options[:project_name],
        version_info: Display.version_info(options[:app_version] || info["CFBundleShortVersionString"],
                                           options[:build_number] || info["CFBundleVersion"])
      }
    end
  end
end
