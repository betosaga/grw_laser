require "json"
require "fileutils"
require "open3"
require "openssl"
require "digest"
require "tmpdir"
require "time"

module AppStoreRelease
  class Error < StandardError; end

  class Project
    attr_reader :config, :root, :state_path, :output

    def initialize(config_path)
      @root = File.expand_path("../..", __dir__)
      @config = JSON.parse(File.read(File.expand_path(config_path)))
      @output = File.join(root, "build", "appstore")
      @state_path = File.join(output, "latest.json")
      validate_config!
    end

    def validate_config!
      raise Error, "schema_version deve essere 1" unless config["schema_version"] == 1
      %w[app_name bundle_id team_id].each { |k| required!(config[k], k) }
      raise Error, "team_id non valido" unless config["team_id"].match?(/\A[A-Z0-9]{10}\z/)
      %w[workspace scheme configuration pubspec].each { |k| required!(config.fetch("project")[k], "project.#{k}") }
      raise Error, "La configurazione Xcode deve essere Release o Release-<flavor>" unless config.dig("project", "configuration").match?(/\ARelease(?:-.+)?\z/)
      targets = config.fetch("targets")
      ids = targets.map { |t| t.fetch("bundle_id") }
      raise Error, "targets deve contenere il bundle principale e identificatori univoci" unless ids.include?(config["bundle_id"]) && ids.uniq == ids
      args = config.dig("project", "flutter_args")
      raise Error, "flutter_args deve essere un array di stringhe" unless args.is_a?(Array) && args.all? { |a| a.is_a?(String) }
      forbidden = /\A--(?:build-name|build-number|debug|profile|release|config-only|codesign|no-codesign)(?:=|\z)/
      raise Error, "flutter_args non può cambiare versione, firma o modalità di build" if args.any? { |a| a.match?(forbidden) }
      raise Error, "signing_auth deve essere api_key o xcode_account" unless %w[api_key xcode_account].include?(config.dig("apple", "signing_auth"))
      config.fetch("quality_commands").each do |command|
        raise Error, "quality_commands richiede array di argomenti, senza shell" unless command.is_a?(Array) && !command.empty? && command.all? { |a| a.is_a?(String) && !a.empty? }
      end
    end

    def required!(value, label)
      raise Error, "Configurazione mancante: #{label}" unless value.is_a?(String) && !value.strip.empty?
      value
    end

    def path(relative)
      File.expand_path(relative, root)
    end

    def credentials
      apple = config.fetch("apple")
      id = ENV["ASC_KEY_ID"] || apple["key_id"]
      issuer = ENV["ASC_ISSUER_ID"] || apple["issuer_id"]
      file = File.expand_path(required!(ENV["ASC_KEY_FILE"] || apple["key_file"], "apple.key_file"))
      required!(id, "apple.key_id")
      required!(issuer, "apple.issuer_id (firma automatica con chiave del team)") if apple["signing_auth"] == "api_key"
      raise Error, "Chiave privata non leggibile: #{file}" unless File.file?(file) && File.readable?(file)
      raise Error, "La chiave privata deve restare fuori dal repository" if File.realpath(file).start_with?(root + "/")
      key = OpenSSL::PKey.read(File.read(file))
      raise Error, "Serve una chiave privata EC P-256 .p8" unless key.is_a?(OpenSSL::PKey::EC) && key.private? && key.group.curve_name == "prime256v1"
      {key_id: id, issuer_id: issuer, key_filepath: file}
    rescue OpenSSL::PKey::PKeyError, OpenSSL::PKey::ECError
      raise Error, "Il file .p8 non contiene una chiave privata valida"
    end

    def version
      match = File.read(path(config.dig("project", "pubspec"))).match(/^version:\s*["']?(\d+\.\d+\.\d+)\+(\d+)["']?\s*(?:#.*)?$/)
      raise Error, "pubspec: serve version: x.y.z+N, con N intero" unless match
      [match[1], Integer(match[2], 10)]
    end

    def production_checks!
      config.fetch("production_checks").each do |check|
        text = File.read(path(check.fetch("file")))
        raise Error, check.fetch("description") unless Regexp.new(check.fetch("pattern")).match?(text)
      end
    end

    def capture(*command, input: nil)
      stdout, stderr, status = Open3.capture3([command.first, command.first], *command.drop(1), chdir: root, stdin_data: input.to_s)
      raise Error, "#{command.first} non riuscito: #{stderr.strip}" unless status.success?
      stdout
    end

    def run!(*command)
      puts "> #{command.join(' ')}"
      raise Error, "Comando non riuscito: #{command.first}" unless system([command.first, command.first], *command.drop(1), chdir: root)
    end

    def doctor
      failures = []
      checks = {
        "macOS" => -> { raise Error, "Serve macOS" unless RUBY_PLATFORM.include?("darwin") },
        "Ruby >= 3.3" => -> { raise Error, "Aggiornare Ruby" if Gem::Version.new(RUBY_VERSION) < Gem::Version.new("3.3") },
        "Xcode" => -> { puts capture("xcodebuild", "-version").strip },
        "Flutter nel PATH" => -> { raise Error, "flutter non trovato" unless ENV.fetch("PATH").split(File::PATH_SEPARATOR).any? { |dir| File.executable?(File.join(dir, "flutter")) } },
        "Workspace" => -> { raise Error, "Workspace mancante" unless File.directory?(path(config.dig("project", "workspace"))) },
        "Versione" => -> { puts "Versione sorgente: #{version.join('+')}" },
        "Configurazione produzione" => -> { production_checks! },
        "Credenziali" => -> { credentials; puts "Chiave .p8 valida (contenuto non mostrato)" }
      }
      checks.each do |label, check|
        check.call
        puts "OK: #{label}"
      rescue Error, Errno::ENOENT => e
        failures << "#{label}: #{e.message}"
        puts "MANCANTE: #{failures.last}"
      end
      puts "La firma effettiva e i permessi Apple si verificano durante archive/export; il controllo locale non li certifica."
      failures.empty?
    end

    def with_lock
      FileUtils.mkdir_p(output)
      File.open(File.join(output, ".lock"), "w") do |file|
        raise Error, "Un'altra pubblicazione è già in corso in questo progetto" unless file.flock(File::LOCK_EX | File::LOCK_NB)
        yield
      end
    end

    def state
      return nil unless File.file?(state_path)
      data = JSON.parse(File.read(state_path))
      raise Error, "Il manifest appartiene a un'altra app/team" unless data["bundle_id"] == config["bundle_id"] && data["team_id"] == config["team_id"]
      data
    end

    def save_state(data)
      data["updated_at"] = Time.now.utc.iso8601
      [path(File.join(data.fetch("artifact_dir"), "manifest.json")), state_path].each do |file|
        FileUtils.mkdir_p(File.dirname(file))
        File.write(file + ".tmp", JSON.pretty_generate(data) + "\n")
        File.rename(file + ".tmp", file)
      end
    end

    def self.next_build(local:, remote:, previous:)
      numbers = remote.map do |number|
        raise Error, "Build remota non intera: #{number}; scegliere una strategia compatibile prima di continuare" unless number.to_s.match?(/\A\d+\z/)
        number.to_i
      end
      [local, (numbers.max || 0) + 1, previous.to_i + 1].max
    end

    def prepare(remote_numbers, app_id)
      previous = state
      raise Error, "Upload precedente incerto: eseguire status prima di una nuova build" if previous && previous["stage"] == "uploading"
      name, local = version
      reserved = Dir.glob(File.join(output, "*-*", "manifest.json")).map { |file| JSON.parse(File.read(file))["build_number"].to_i }
      number = self.class.next_build(local: local, remote: remote_numbers, previous: ([previous&.fetch("build_number", 0).to_i] + reserved).max)
      data = {
        "bundle_id" => config["bundle_id"], "team_id" => config["team_id"],
        "app_id" => app_id, "version" => name, "build_number" => number,
        "artifact_dir" => "build/appstore/#{name}-#{number}", "stage" => "building",
        "git_commit" => capture("git", "rev-parse", "HEAD").strip,
        "git_status" => capture("git", "status", "--porcelain"),
        "created_at" => Time.now.utc.iso8601
      }
      save_state(data)
      data
    end

    def signing_args
      args = ["-allowProvisioningUpdates"]
      if config.dig("apple", "signing_auth") == "api_key"
        auth = credentials
        args += ["-authenticationKeyPath", auth[:key_filepath], "-authenticationKeyID", auth[:key_id], "-authenticationKeyIssuerID", auth[:issuer_id]]
      end
      args
    end

    def build!(data)
      production_checks!
      run!("flutter", "pub", "get")
      config.fetch("quality_commands").each { |command| run!(*command) }
      project = config.fetch("project")
      run!("flutter", "build", "ios", "--release", "--config-only", "--no-codesign", "--no-pub", "--build-name=#{data['version']}", "--build-number=#{data['build_number']}", *project.fetch("flutter_args"))
      directory = path(data.fetch("artifact_dir"))
      archive = File.join(directory, "App.xcarchive")
      run!("xcodebuild", "-workspace", path(project.fetch("workspace")), "-scheme", project.fetch("scheme"), "-configuration", project.fetch("configuration"), "-destination", "generic/platform=iOS", "-archivePath", archive, *signing_args, "DEVELOPMENT_TEAM=#{config['team_id']}", "CODE_SIGN_STYLE=Automatic", "FLUTTER_BUILD_NAME=#{data['version']}", "FLUTTER_BUILD_NUMBER=#{data['build_number']}", "archive")
      data["stage"] = "archived"
      save_state(data)
      export!(data)
    end

    def export!(data)
      raise Error, "Esportazione non consentita nello stato #{data['stage']}" unless %w[building archived].include?(data["stage"])
      directory = path(data.fetch("artifact_dir"))
      archive = File.join(directory, "App.xcarchive")
      # L'Info.plist dell'archivio contiene Date: usare CFPropertyList, non JSON.
      require "cfpropertylist"
      metadata = CFPropertyList.native_types(CFPropertyList::List.new(file: File.join(archive, "Info.plist")).value)
      self.class.validate_archive_properties!(metadata.fetch("ApplicationProperties"), config, data)
      data["stage"] = "archived"
      save_state(data)
      export_options = {
        "method" => "app-store-connect", "destination" => "export", "teamID" => config["team_id"],
        "signingStyle" => "automatic", "manageAppVersionAndBuildNumber" => false,
        "uploadSymbols" => true, "testFlightInternalTestingOnly" => false
      }
      options = File.join(directory, "ExportOptions.plist")
      File.write(options, JSON.generate(export_options))
      run!("plutil", "-convert", "xml1", options)
      run!("xcodebuild", "-exportArchive", "-archivePath", archive, "-exportPath", File.join(directory, "export"), "-exportOptionsPlist", options, *signing_args)
      accept_export!(data)
    end

    def self.validate_archive_properties!(properties, config, data)
      unless properties["CFBundleIdentifier"] == config["bundle_id"] && properties["Team"] == config["team_id"] && properties["CFBundleShortVersionString"] == data["version"] && properties["CFBundleVersion"] == data["build_number"].to_s
        raise Error, "Archivio diverso da app, team o versione del manifest"
      end
    end

    def accept_export!(data)
      raise Error, "IPA già registrato o upload iniziato" unless %w[building archived].include?(data["stage"])
      directory = path(data.fetch("artifact_dir"))
      ipas = Dir.glob(File.join(directory, "export", "*.ipa"))
      raise Error, "Atteso un solo IPA esportato" unless ipas.length == 1
      data["ipa"] = ipas.first.delete_prefix(root + "/")
      verify_ipa!(data)
      data["ipa_sha256"] = Digest::SHA256.file(ipas.first).hexdigest
      data["stage"] = "built"
      save_state(data)
      puts "IPA verificato: #{ipas.first}"
    end

    def plist(file)
      JSON.parse(capture("plutil", "-convert", "json", "-o", "-", file))
    end

    def verify_ipa!(data)
      file = path(data.fetch("ipa"))
      raise Error, "IPA modificato rispetto al manifest" if data["ipa_sha256"] && Digest::SHA256.file(file).hexdigest != data["ipa_sha256"]
      Dir.mktmpdir("saga-ipa-") do |tmp|
        run!("ditto", "-x", "-k", file, tmp)
        apps = Dir.glob(File.join(tmp, "Payload", "*.app"))
        raise Error, "Payload IPA non valido" unless apps.length == 1
        raise Error, "Bundle principale errato" unless plist(File.join(apps.first, "Info.plist"))["CFBundleIdentifier"] == config["bundle_id"]
        bundles = apps + Dir.glob(File.join(apps.first, "**", "*.appex"))
        ids = bundles.map { |bundle| plist(File.join(bundle, "Info.plist"))["CFBundleIdentifier"] }
        raise Error, "Target IPA diversi da quelli configurati: #{ids.join(', ')}" unless ids.sort == config.fetch("targets").map { |t| t.fetch("bundle_id") }.sort
        bundles.each { |bundle| verify_bundle!(bundle, data) }
      end
    end

    def verify_bundle!(bundle, data)
      info = plist(File.join(bundle, "Info.plist"))
      id = info.fetch("CFBundleIdentifier")
      raise Error, "Versione/build non allineati: #{id}" unless info["CFBundleShortVersionString"] == data["version"] && info["CFBundleVersion"] == data["build_number"].to_s
      run!("codesign", "--verify", "--deep", "--strict", bundle)
      xml = capture("security", "cms", "-D", "-i", File.join(bundle, "embedded.mobileprovision"))
      require "cfpropertylist"
      profile = CFPropertyList.native_types(CFPropertyList::List.new(data: xml).value)
      self.class.validate_profile!(profile, config, id)
      entitlements_xml = capture("codesign", "-d", "--entitlements", ":-", bundle)
      entitlements = JSON.parse(capture("plutil", "-convert", "json", "-o", "-", "-", input: entitlements_xml))
      self.class.validate_entitlements!(entitlements, profile.fetch("Entitlements"), config, id)
    end

    def self.validate_profile!(profile, config, id, now: Time.now)
      raise Error, "Profilo non App Store: #{id}" if profile.key?("ProvisionedDevices") || profile["ProvisionsAllDevices"] || profile.dig("Entitlements", "get-task-allow")
      raise Error, "Team del profilo errato: #{id}" unless profile.fetch("TeamIdentifier").include?(config["team_id"])
      raise Error, "Profilo scaduto: #{id}" unless Time.parse(profile.fetch("ExpirationDate").to_s) > now
    end

    def self.validate_entitlements!(signed, profile, config, id)
      raise Error, "Team firma errato: #{id}" unless signed["com.apple.developer.team-identifier"] == config["team_id"]
      raise Error, "Application identifier errato: #{id}" unless signed["application-identifier"] == profile["application-identifier"] && signed["application-identifier"].to_s.end_with?(".#{id}")
      raise Error, "Firma di sviluppo: #{id}" if signed["get-task-allow"]
      expected = config.fetch("targets").find { |t| t["bundle_id"] == id }.fetch("app_groups", [])
      actual = signed.fetch("com.apple.security.application-groups", [])
      raise Error, "App Group errati: #{id}" unless expected.sort == actual.sort && (expected - profile.fetch("com.apple.security.application-groups", [])).empty?
      raise Error, "Push non di produzione: #{id}" if signed.key?("aps-environment") && signed["aps-environment"] != "production"
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    project = AppStoreRelease::Project.new(ENV.fetch("SAGA_RELEASE_CONFIG", File.expand_path("../appstore.json", __dir__)))
    exit(project.doctor ? 0 : 1)
  rescue AppStoreRelease::Error, KeyError, JSON::ParserError, Errno::ENOENT => e
    warn e.message
    exit 1
  end
end
