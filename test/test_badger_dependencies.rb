# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/appship"

class BadgerDependenciesTest < Minitest::Test
  class FakeRunner
    attr_reader :calls
    attr_accessor :on_call

    def initialize
      @calls = []
    end

    def run!(argv)
      @calls << [:run, argv]
      on_call&.call(:run, argv)
      true
    end

    def run_interactive!(argv)
      @calls << [:interactive, argv]
      on_call&.call(:interactive, argv)
      true
    end
  end

  def setup
    @original_path = ENV["PATH"]
    @original_which = Appship::Runner.method(:which)
    @original_brew = Appship::Badger.method(:homebrew_command)
    @commands = {}
    commands = @commands
    Appship::Runner.define_singleton_method(:which) { |name| commands[name] }
    Appship::Badger.define_singleton_method(:homebrew_command) { commands["brew"] }
    @runner = FakeRunner.new
  end

  def teardown
    ENV["PATH"] = @original_path
    Appship::Runner.define_singleton_method(:which, @original_which)
    Appship::Badger.define_singleton_method(:homebrew_command, @original_brew)
  end

  def check
    result = nil
    capture_io { result = Appship::Badger.ensure_imagemagick!(runner: @runner) }
    result
  end

  def test_existing_magick_or_convert_does_not_install_anything
    %w[magick convert].each do |tool|
      @commands.clear
      @commands[tool] = "/test/bin/#{tool}"
      assert_equal "/test/bin/#{tool}", check
    end
    assert_empty @runner.calls
    assert_equal @original_path, ENV["PATH"]
  end

  def test_installs_imagemagick_with_existing_homebrew_and_updates_current_path
    @commands["brew"] = "/test/homebrew/bin/brew"
    @runner.on_call = lambda do |_kind, argv|
      assert_equal [@commands["brew"], "install", "imagemagick"], argv
      @commands["magick"] = "/test/homebrew/bin/magick"
    end

    assert_equal "/test/homebrew/bin/magick", check
    assert_equal :interactive, @runner.calls.first.first
    assert_equal "/test/homebrew/bin", ENV["PATH"].split(File::PATH_SEPARATOR).first
  end

  def test_existing_homebrew_tools_outside_path_do_not_get_reinstalled
    @commands["brew"] = "/test/homebrew/bin/brew"
    ENV["PATH"] = "/usr/bin:/bin"
    commands = @commands
    Appship::Runner.define_singleton_method(:which) do |name|
      next "/test/homebrew/bin/magick" if name == "magick" && ENV["PATH"].split(":").include?("/test/homebrew/bin")

      commands[name]
    end

    assert_equal "/test/homebrew/bin/magick", check
    assert_empty @runner.calls
  end

  def test_interactive_runner_passes_arguments_without_a_shell
    runner = Appship::Runner.new
    calls = []
    runner.define_singleton_method(:system) { |*argv| calls << argv; true }

    assert runner.run_interactive!(["/bin/bash", "/tmp/installer with spaces.sh"])
    assert_equal [["/bin/bash", "/tmp/installer with spaces.sh"]], calls

    runner.define_singleton_method(:system) { |*| false }
    assert_raises(Appship::CommandError) { runner.run_interactive!(["/bin/bash", "/tmp/installer.sh"]) }
  end

  def test_bootstraps_homebrew_then_installs_imagemagick_and_removes_installer
    installer_path = nil
    @runner.on_call = lambda do |kind, argv|
      if kind == :run
        assert_equal "https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh", argv.last
        installer_path = argv[argv.index("--output") + 1]
        assert File.file?(installer_path)
      elsif argv.first == "/bin/bash"
        assert_equal installer_path, argv.last
        @commands["brew"] = "/opt/homebrew/bin/brew"
      else
        assert_equal ["/opt/homebrew/bin/brew", "install", "imagemagick"], argv
        @commands["magick"] = "/opt/homebrew/bin/magick"
      end
    end

    assert_equal "/opt/homebrew/bin/magick", check
    assert_equal [:run, :interactive, :interactive], @runner.calls.map(&:first)
    refute File.exist?(installer_path)
  end

  def test_failed_download_does_not_run_homebrew_installer
    @runner.on_call = ->(*) { raise Appship::CommandError, "download failed" }

    error = assert_raises(Appship::ConfigurationError) { check }
    assert_includes error.message, "download failed"
    assert_equal [:run], @runner.calls.map(&:first)
    refute File.exist?(@runner.calls.first.last[@runner.calls.first.last.index("--output") + 1])
  end

  def test_failed_homebrew_installation_stops_before_formula_installation
    @runner.on_call = lambda do |kind, _argv|
      raise Appship::CommandError, "sudo denied" if kind == :interactive
    end

    error = assert_raises(Appship::ConfigurationError) { check }
    assert_includes error.message, "sudo denied"
    assert_equal 2, @runner.calls.length
    refute File.exist?(@runner.calls.last.last.last)
  end

  def test_installer_success_without_brew_is_an_error
    error = assert_raises(Appship::ConfigurationError) { check }

    assert_includes error.message, "仍未找到 brew"
    assert_equal 2, @runner.calls.length
  end

  def test_formula_install_failure_is_not_silently_ignored
    @commands["brew"] = "/opt/homebrew/bin/brew"
    @runner.on_call = ->(*) { raise Appship::CommandError, "install failed" }

    error = assert_raises(Appship::ConfigurationError) { check }
    assert_includes error.message, "install failed"
  end

  def test_formula_success_without_magick_is_an_error
    @commands["brew"] = "/opt/homebrew/bin/brew"

    error = assert_raises(Appship::ConfigurationError) { check }
    assert_includes error.message, "仍未找到 magick 或 convert"
    assert_equal 1, @runner.calls.length
  end

  def test_builder_checks_dependencies_before_any_build_or_packaging
    original = Appship::Badger.method(:ensure_imagemagick!)
    error = Appship::ConfigurationError.new("dependency install failed")
    Appship::Badger.define_singleton_method(:ensure_imagemagick!) { |**| raise error }
    builder = Appship::Builder.new(runner: @runner)

    assert_same error, assert_raises(Appship::ConfigurationError) { builder.build!(badge: "DEBUG") }
    assert_same error, assert_raises(Appship::ConfigurationError) { builder.package!(badge: "DEBUG") }
    assert_empty @runner.calls
  ensure
    Appship::Badger.define_singleton_method(:ensure_imagemagick!, original)
  end
end
