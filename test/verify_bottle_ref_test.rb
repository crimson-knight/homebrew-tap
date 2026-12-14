require "fileutils"
require "minitest/autorun"
require "open3"
require "tmpdir"
require "yaml"

# Exercise the verifier's own fetch and checkout with two local commits.
class VerifyBottleRefTest < Minitest::Test
  STEPS = YAML.load_file(File.expand_path("../.github/workflows/verify-bottles.yml", __dir__))
    .fetch("jobs").fetch("verify").fetch("steps")

  def git(*args)
    out, status = Open3.capture2e("git", *args, chdir: @dir)
    assert status.success?, out
    out.strip
  end

  def setup
    @dir = Dir.mktmpdir
    git("init", "-q")
    git("config", "user.name", "Fixture")
    git("config", "user.email", "fixture@example.com")
    FileUtils.mkdir_p(File.join(@dir, "Formula"))
    FileUtils.cp(File.expand_path("../Formula/engram.rb", __dir__), File.join(@dir, "Formula"))
    git("add", "Formula/engram.rb")
    tree = git("write-tree")
    @dispatch = git("commit-tree", tree, "-m", "Dispatch")
    @explicit = git("commit-tree", tree, "-p", @dispatch, "-m", "Caller")
    git("update-ref", "refs/heads/source", @explicit)
    git("remote", "add", "origin", @dir)
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def checkout(ref)
    selector = STEPS.find { |entry| entry["id"] == "tap" }
    initial = STEPS.find { |entry| entry["uses"].to_s.start_with?("actions/checkout@") }
    restore = STEPS.find { |entry| entry["name"] == "Put the tap at the commit under test" }
    assert_equal "${{ inputs.ref }}", selector.fetch("env").fetch("REQUESTED_REF")
    assert_equal "${{ steps.tap.outputs.ref }}", initial.fetch("with").fetch("ref")
    assert_equal "${{ steps.tap.outputs.ref }}", restore.fetch("env").fetch("COMMIT")
    output = File.join(@dir, "outputs")
    env = {"GITHUB_OUTPUT" => output, "REQUESTED_REF" => ref, "GITHUB_SHA" => @dispatch}
    _, err, status = Open3.capture3(env, "bash", "-eo", "pipefail", "-c", selector.fetch("run"), chdir: @dir)
    assert status.success?, err
    commit = File.readlines(output).last.chomp.sub(/\Aref=/, "")
    script = "brew() { pwd; }\n" + restore.fetch("run")
    Open3.capture3({"COMMIT" => commit, "LC_ALL" => "C"}, "bash", "-eo", "pipefail", "-c", script, chdir: @dir)
  end

  def test_explicit_caller_and_manual_dispatch
    [[@explicit, @explicit], [nil, @dispatch], ["", @dispatch]].each do |input, expected|
      out, err, status = checkout(input)
      assert status.success?, err
      assert_equal "tap is at #{expected}\n", out
      assert_equal expected, git("rev-parse", "HEAD")
    end
  end

  def test_selected_formula_needs_no_checkout_test_file
    out, err, status = checkout(@explicit)
    assert status.success?, err
    assert_equal "tap is at #{@explicit}\n", out
    assert File.file?(File.join(@dir, "Formula/engram.rb"))
    refute File.exist?(File.join(@dir, "test/verify_bottle_ref_test.rb"))
    # Run any shell steps between the selected checkout and Homebrew setup.
    first = STEPS.index { |step| step["name"] == "Check out the published tap" }
    last = STEPS.index { |step| step["name"] == "Set up Homebrew" }
    STEPS[(first + 1)...last].each do |step|
      output, result = Open3.capture2e("bash", "-eo", "pipefail", "-c", step.fetch("run"), chdir: @dir)
      assert result.success?, output
    end
  end

  def test_unresolvable_caller_ref_stops_checkout
    out, err, status = checkout("missing-ref")
    assert_equal 128, status.exitstatus
    assert_equal "fatal: couldn't find remote ref missing-ref", err.strip
    assert_empty out
  end
end
