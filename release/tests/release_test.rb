require "minitest/autorun"
require_relative "../lib/workflow"

class FixtureProject < AppStoreRelease::Project
  attr_accessor :verified, :verification_error

  def initialize(directory)
    fixture_config = {
      "schema_version" => 1, "app_name" => "Example", "bundle_id" => "com.example.app", "team_id" => "TESTTEAM01",
      "apple" => {"signing_auth" => "api_key"},
      "project" => {"workspace" => "ios/Runner.xcworkspace", "scheme" => "Runner", "configuration" => "Release", "pubspec" => "pubspec.yaml", "flutter_args" => []},
      "targets" => [{"bundle_id" => "com.example.app", "app_groups" => ["group.com.example"]}],
      "production_checks" => [], "quality_commands" => []
    }
    fixture_path = File.join(directory, "config.json")
    File.write(fixture_path, JSON.generate(fixture_config))
    super(fixture_path)
    @root = directory
    @output = File.join(root, "build", "appstore")
    @state_path = File.join(output, "latest.json")
    File.write(File.join(root, "pubspec.yaml"), "version: 1.0.15+142\r\n")
    @verified = 0
  end

  def capture(*command, **)
    command.include?("HEAD") ? "fixture-commit\n" : " M lib/example.dart\n"
  end

  def verify_ipa!(_)
    @verified += 1
    raise verification_error if verification_error
  end
end

class FixturePortal
  attr_reader :app_id, :uploads
  attr_accessor :remote, :upload_error, :delivery

  def initialize
    @app_id = "123456789"
    @remote = []
    @uploads = []
  end

  def builds(**)
    remote
  end

  def upload_status(**)
    delivery
  end

  def upload(ipa, data)
    uploads << [ipa, data.dup]
    raise upload_error if upload_error
  end
end

class ReleaseTest < Minitest::Test
  Error = AppStoreRelease::Error
  Project = AppStoreRelease::Project

  def setup
    @directory = Dir.mktmpdir("release-test-")
    @project = FixtureProject.new(@directory)
    @portal = FixturePortal.new
    @workflow = AppStoreRelease::Workflow.new(@project, @portal)
    @state = {
      "bundle_id" => @project.config["bundle_id"], "team_id" => @project.config["team_id"],
      "app_id" => @portal.app_id, "version" => "1.0.15", "build_number" => 143,
      "artifact_dir" => "build/appstore/1.0.15-143", "stage" => "built",
      "ipa" => "build/appstore/1.0.15-143/export/App.ipa", "ipa_sha256" => "a" * 64
    }
    @project.save_state(@state)
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def quiet
    capture_io { yield }
  end

  def remote(state: "VALID", version: "1.0.15", number: "143")
    {"id" => "apple-build", "version" => version, "number" => number,
     "processing_state" => state, "missing_export_compliance" => false}
  end

  def test_build_number_accounts_for_remote_and_reserved_builds
    assert_equal 151, Project.next_build(local: 142, remote: %w[149 130 150], previous: 148)
    assert_equal 160, Project.next_build(local: 160, remote: [], previous: nil)
    assert_equal 201, Project.next_build(local: 142, remote: %w[150], previous: 200)
    assert_raises(Error) { Project.next_build(local: 142, remote: ["1.2.3"], previous: nil) }
  end

  def test_crlf_pubspec_and_build_overrides
    assert_equal ["1.0.15", 142], @project.version
    @project.config["project"]["flutter_args"] = ["--build-number=2"]
    assert_raises(Error) { @project.validate_config! }
  end

  def test_rejects_debug_configuration
    @project.config["project"]["configuration"] = "Debug"
    assert_raises(Error) { @project.validate_config! }
  end

  def test_manifest_cannot_be_used_for_another_app
    @state["bundle_id"] = "another.app"
    @project.save_state(@state)
    assert_raises(Error) { @workflow.upload }
    assert_empty @portal.uploads
  end

  def test_manifest_cannot_be_used_for_another_apple_record
    @state["app_id"] = "another-id"
    @project.save_state(@state)
    assert_raises(Error) { @workflow.upload }
    assert_empty @portal.uploads
  end

  def test_successful_upload_is_persisted_before_processing
    quiet { @workflow.upload }
    assert_equal "uploaded", @project.state["stage"]
    assert_equal 1, @portal.uploads.size
    assert_equal 1, @project.verified
    assert_equal "uploading", @portal.uploads.first.last["stage"]
  end

  def test_accepted_upload_is_not_repeated_when_api_has_not_propagated
    @state["stage"] = "uploaded"
    @project.save_state(@state)
    quiet { @workflow.upload(retry_uncertain: true) }
    assert_empty @portal.uploads
  end

  def test_interrupted_upload_is_not_blindly_retried
    @portal.upload_error = Error.new("Connection lost")
    quiet { assert_raises(Error) { @workflow.upload } }
    assert_equal "uploading", @project.state["stage"]
    @portal.upload_error = nil
    assert_raises(Error) { @workflow.upload }
    assert_equal 1, @portal.uploads.size
  end

  def test_explicit_retry_reuses_the_existing_build
    @state["stage"] = "uploading"
    @project.save_state(@state)
    quiet { @workflow.upload(retry_uncertain: true) }
    assert_equal 143, @portal.uploads.first.last["build_number"]
    assert_equal "uploaded", @project.state["stage"]
  end

  def test_existing_remote_build_resolves_uncertain_upload
    @state["stage"] = "uploading"
    @project.save_state(@state)
    @portal.remote = [remote]
    quiet { @workflow.upload }
    assert_empty @portal.uploads
    assert_equal "processed", @project.state["stage"]
    assert_equal "apple-build", @project.state["apple_build_id"]
  end

  def test_other_version_or_build_does_not_count_as_uploaded
    @portal.remote = [remote(version: "1.0.14"), remote(number: "144")]
    quiet { @workflow.upload }
    assert_equal 1, @portal.uploads.size
    assert_equal "uploaded", @project.state["stage"]
  end

  def test_apple_rejection_does_not_trigger_a_second_upload
    @state["stage"] = "uploaded"
    @project.save_state(@state)
    @portal.remote = [remote(state: "INVALID")]
    quiet { assert_raises(Error) { @workflow.upload } }
    assert_empty @portal.uploads
    assert_equal "rejected_binary", @project.state["stage"]
  end

  def test_remote_collision_before_upload_does_not_claim_success
    @portal.remote = [remote]
    quiet { assert_raises(Error) { @workflow.upload } }
    assert_empty @portal.uploads
    assert_equal "built", @project.state["stage"]
  end

  def test_changed_ipa_is_rejected_before_extraction
    file = @project.path(@state.fetch("ipa"))
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "modified binary")
    error = assert_raises(Error) do
      Project.instance_method(:verify_ipa!).bind_call(@project, @state)
    end
    assert_match(/IPA modificato/, error.message)
  end

  def test_installation_preserves_instructions_and_refuses_overwrite
    FileUtils.mkdir_p(File.join(@directory, "ios"))
    agents = File.join(@directory, "AGENTS.md")
    File.write(agents, "# Existing instructions\nKeep these.\n")
    installer = File.expand_path("../install.rb", __dir__)
    _, stderr, result = Open3.capture3(RbConfig.ruby, installer, @directory)
    assert result.success?, stderr
    assert File.read(agents).start_with?("# Existing instructions\nKeep these.\n")
    assert_includes File.read(agents), "release/README.md"
    refute File.exist?(File.join(@directory, "release", "vendor"))
    assert_empty Dir.glob(File.join(@directory, "release", "**", "*.p8"))
    copied_config = File.join(@directory, "release", "appstore.json")
    original_config = File.read(copied_config)
    _, _, second = Open3.capture3(RbConfig.ruby, installer, @directory)
    refute second.success?
    assert_equal original_config, File.read(copied_config)
    stdout, stderr, loaded = Open3.capture3(
      RbConfig.ruby, "-I", File.join(@directory, "release", "lib"), "-r", "appstore",
      "-e", "puts AppStoreRelease::Project.new(ARGV.fetch(0)).root", copied_config
    )
    assert loaded.success?, stderr
    assert_equal File.realpath(@directory), File.realpath(stdout.strip)
  end

  def test_missing_hash_or_failed_verification_prevents_upload
    @state.delete("ipa_sha256")
    @project.save_state(@state)
    assert_raises(Error) { @workflow.upload }
    @state["ipa_sha256"] = "b" * 64
    @project.save_state(@state)
    @project.verification_error = Error.new("IPA modified")
    assert_raises(Error) { @workflow.upload }
    assert_empty @portal.uploads
    assert_equal "built", @project.state["stage"]
  end

  def test_preparing_new_build_keeps_pubspec_and_reserves_numbers
    data = @project.prepare(["145"], @portal.app_id)
    assert_equal 146, data["build_number"]
    assert_equal ["1.0.15", 142], @project.version
    File.delete(@project.state_path)
    assert_equal 147, @project.prepare([], @portal.app_id)["build_number"]
  end

  def test_uncertain_upload_blocks_new_build
    @state["stage"] = "uploading"
    @project.save_state(@state)
    assert_raises(Error) { @project.prepare([], @portal.app_id) }
  end

  def test_export_cannot_replace_an_ipa_after_upload_started
    @state["stage"] = "uploading"
    assert_raises(Error) { @project.export!(@state) }
    assert_raises(Error) { @project.accept_export!(@state) }
  end

  def test_export_rejects_an_archive_from_another_app_team_or_version
    properties = {
      "CFBundleIdentifier" => @project.config["bundle_id"], "Team" => @project.config["team_id"],
      "CFBundleShortVersionString" => @state["version"], "CFBundleVersion" => @state["build_number"].to_s
    }
    Project.validate_archive_properties!(properties, @project.config, @state)
    properties.keys.each do |key|
      assert_raises(Error) { Project.validate_archive_properties!(properties.merge(key => "other"), @project.config, @state) }
    end
  end

  def test_an_archived_build_is_not_reported_as_our_upload_when_number_collides
    @state["stage"] = "archived"
    @project.save_state(@state)
    @portal.remote = [remote]
    assert_raises(Error) { @workflow.status }
    assert_equal "archived", @project.state["stage"]
  end

  def test_processing_delivery_prevents_duplicate_before_build_is_visible
    @state["stage"] = "uploading"
    @project.save_state(@state)
    @portal.delivery = {"id" => "delivery-id", "state" => "PROCESSING", "errors" => [], "warnings" => []}
    quiet { @workflow.upload(retry_uncertain: true) }
    assert_empty @portal.uploads
    assert_equal "uploaded", @project.state["stage"]
    assert_equal "PROCESSING", @project.state["upload_state"]
  end

  def test_rejected_delivery_is_reported_before_build_is_visible
    @state["stage"] = "uploaded"
    @project.save_state(@state)
    @portal.delivery = {"id" => "delivery-id", "state" => "FAILED", "errors" => [{"message" => "Invalid binary"}], "warnings" => []}
    quiet { assert_raises(Error) { @workflow.status } }
    assert_equal "rejected_binary", @project.state["stage"]
    assert_equal @portal.delivery["errors"], @project.state["upload_errors"]
  end

  def test_delivery_collision_does_not_claim_our_ipa_was_uploaded
    @portal.delivery = {"id" => "delivery-id", "state" => "PROCESSING", "errors" => [], "warnings" => []}
    assert_raises(Error) { @workflow.upload }
    assert_empty @portal.uploads
    assert_equal "built", @project.state["stage"]
  end

  def test_lock_prevents_concurrent_releases
    @project.with_lock do
      assert_raises(Error) { @project.with_lock { flunk "Concurrent release allowed" } }
    end
  end

  def test_rejects_adhoc_enterprise_expired_and_wrong_team_profiles
    profile = {"Entitlements" => {"get-task-allow" => false}, "TeamIdentifier" => [@project.config["team_id"]], "ExpirationDate" => Time.now + 3600}
    Project.validate_profile!(profile, @project.config, "com.example.app")
    [
      profile.merge("ProvisionedDevices" => ["device"]),
      profile.merge("ProvisionsAllDevices" => true),
      profile.merge("ExpirationDate" => Time.now - 3600),
      profile.merge("TeamIdentifier" => ["OTHERTEAM1"])
    ].each { |invalid| assert_raises(Error) { Project.validate_profile!(invalid, @project.config, "com.example.app") } }
  end

  def test_rejects_mismatched_groups_development_push_and_wrong_team
    id = "com.example.app"
    signed = {
      "application-identifier" => "#{@project.config['team_id']}.#{id}",
      "com.apple.developer.team-identifier" => @project.config["team_id"],
      "com.apple.security.application-groups" => ["group.com.example"],
      "get-task-allow" => false, "aps-environment" => "production"
    }
    Project.validate_entitlements!(signed, signed, @project.config, id)
    [
      signed.merge("com.apple.security.application-groups" => []),
      signed.merge("aps-environment" => "development"),
      signed.merge("com.apple.developer.team-identifier" => "OTHERTEAM1"),
      signed.merge("get-task-allow" => true)
    ].each { |invalid| assert_raises(Error) { Project.validate_entitlements!(invalid, signed, @project.config, id) } }
  end
end
