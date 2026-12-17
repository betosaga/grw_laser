require "fileutils"

# Copia solo sorgenti e configurazione: mai chiavi private, cache o artefatti.
files = %w[
  .gitignore appstore appstore.json Gemfile Gemfile.lock README.md install.rb
  lib/appstore.rb lib/workflow.rb fastlane/Fastfile tests/release_test.rb
]

begin
  raise "Uso: bash release/appstore install /percorso/progetto-flutter" unless ARGV.length == 1
  target = File.realpath(File.expand_path(ARGV.first))
  raise "La destinazione deve contenere pubspec.yaml e ios/" unless File.file?(File.join(target, "pubspec.yaml")) && File.directory?(File.join(target, "ios"))
  destination = File.join(target, "release")
  raise "La destinazione contiene già release/: nessun file sovrascritto" if File.exist?(destination) || File.symlink?(destination)
  agents = File.join(target, "AGENTS.md")
  raise "AGENTS.md è un link simbolico: integrare le istruzioni manualmente" if File.symlink?(agents)
  existing = File.exist?(agents) ? File.binread(agents) : ""
  raise "AGENTS.md non è scrivibile" if File.exist?(agents) && !File.writable?(agents)
  files.each { |file| raise "File del kit mancante: #{file}" unless File.file?(File.join(__dir__, file)) }
  files.each do |file|
    output = File.join(destination, file)
    FileUtils.mkdir_p(File.dirname(output))
    FileUtils.cp(File.join(__dir__, file), output)
  end
  unless existing.include?("release/README.md")
    File.open(agents, "ab") do |file|
      file.write <<~TEXT


        ## Caricamento iOS su App Store Connect

        Per generare e caricare IPA, leggere e seguire `release/README.md` e
        `release/appstore.json`. «Pubblica» significa solo upload su App Store
        Connect: revisione, distribuzione ai tester e rilascio restano manuali.
        Una richiesta esplicita di caricamento autorizza la procedura senza
        un'ulteriore conferma. Una richiesta di configurazione non autorizza upload.
      TEXT
    end
  end
  puts "Kit installato in #{destination}"
  puts "Ora modifica solamente #{File.join(destination, 'appstore.json')} per questa app."
  puts "Poi esegui doctor, setup e check dalla radice del nuovo progetto."
rescue StandardError => e
  warn e.message
  exit 1
end
