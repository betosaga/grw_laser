require_relative "appstore"

module AppStoreRelease
  class Workflow
    def initialize(project, portal)
      @project = project
      @portal = portal
    end

    def check
      @project.production_checks!
      @project.credentials
      puts "App verificata: #{@project.config['bundle_id']} (Apple ID #{@portal.app_id})"
      @portal.signing_report
      numbers = @portal.builds.map { |build| build.fetch("number") }
      version, local = @project.version
      next_number = Project.next_build(local: local, remote: numbers, previous: @project.state&.fetch("build_number", 0))
      puts "Versione sorgente: #{version}; prossimo numero indicativo: #{next_number}"
      puts "Permessi di upload/firma da verificare all'esecuzione; nessuna modifica su Apple."
    end

    def build
      check
      data = @project.prepare(@portal.builds.map { |build| build.fetch("number") }, @portal.app_id)
      @project.build!(data)
    end

    def current
      data = @project.state
      raise Error, "Nessuna build: eseguire build o publish" unless data
      raise Error, "App Apple diversa da quella del manifest" unless data["app_id"] == @portal.app_id
      data
    end

    def export
      @project.export!(current)
    end

    def matching_build(data)
      @portal.builds(version: data.fetch("version"), number: data.fetch("build_number").to_s).find do |build|
        build["version"] == data["version"] && build["number"] == data["build_number"].to_s
      end
    end

    def status
      data = current
      remote = matching_build(data)
      unless remote
        delivery = @portal.upload_status(version: data.fetch("version"), number: data.fetch("build_number").to_s)
        return record_delivery(data, delivery) if delivery
        puts "Build #{data['version']} (#{data['build_number']}) non ancora visibile via API; stato locale: #{data['stage']}."
        return data
      end
      if %w[building archived built].include?(data["stage"])
        raise Error, "Numero di build già presente su Apple prima del nostro upload: generare una nuova build, senza attribuire questo IPA alla build remota"
      end
      data["apple_build_id"] = remote.fetch("id")
      data["processing_state"] = remote.fetch("processing_state")
      data["missing_export_compliance"] = remote["missing_export_compliance"]
      data["stage"] = case remote["processing_state"]
                      when "VALID" then "processed"
                      when "FAILED", "INVALID" then "rejected_binary"
                      else "uploaded"
                      end
      @project.save_state(data)
      puts "App Store Connect: #{data['version']} (#{data['build_number']}) — #{data['processing_state']}"
      puts "https://appstoreconnect.apple.com/apps/#{data['app_id']}/testflight/ios"
      puts "Apple richiede ancora la dichiarazione export compliance; completarla in App Store Connect." if data["missing_export_compliance"]
      raise Error, "Apple ha rifiutato il binario; leggere l'errore Apple prima di generare una nuova build" if data["stage"] == "rejected_binary"
      data
    end

    def record_delivery(data, delivery)
      if %w[building archived built].include?(data["stage"])
        raise Error, "Numero di build già consegnato ad Apple prima del nostro upload: generare una nuova build"
      end
      data["apple_upload_id"] = delivery.fetch("id")
      data["upload_state"] = delivery.fetch("state")
      data["upload_errors"] = delivery.fetch("errors")
      data["upload_warnings"] = delivery.fetch("warnings")
      data["stage"] = delivery["state"] == "FAILED" ? "rejected_binary" : "uploaded"
      @project.save_state(data)
      puts "Consegna Apple #{data['version']} (#{data['build_number']}): #{data['upload_state']}; errori: #{data['upload_errors'].length}, avvisi: #{data['upload_warnings'].length}."
      puts JSON.generate(data["upload_errors"]) unless data["upload_errors"].empty?
      puts JSON.generate(data["upload_warnings"]) unless data["upload_warnings"].empty?
      raise Error, "Apple ha rifiutato la consegna; correggere gli errori riportati prima di una nuova build" if data["stage"] == "rejected_binary"
      data
    end

    def upload(retry_uncertain: false)
      data = current
      return status if matching_build(data) || @portal.upload_status(version: data.fetch("version"), number: data.fetch("build_number").to_s)
      if %w[uploaded processed].include?(data["stage"])
        puts "Upload già accettato da Transporter; attendere la visibilità via API. Nessun nuovo invio."
        return data
      end
      if data["stage"] == "uploading" && !retry_uncertain
        raise Error, "Esito upload incerto: controllare status e log. Dopo la riconciliazione usare upload retry:true se necessario."
      end
      raise Error, "IPA non pronto: stato #{data['stage']}" unless %w[built uploading].include?(data["stage"])
      raise Error, "Manifest senza hash IPA valido" unless data["ipa_sha256"].to_s.match?(/\A[0-9a-f]{64}\z/)
      @project.verify_ipa!(data)
      data["stage"] = "uploading"
      @project.save_state(data)
      @portal.upload(@project.path(data.fetch("ipa")), data)
      data["stage"] = "uploaded"
      @project.save_state(data)
      puts "Upload accettato. Revisione e rilascio restano manuali."
      status
    end
  end
end
