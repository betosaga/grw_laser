# Procedura riutilizzabile per caricare un'app Flutter iOS

Questo è il documento operativo da leggere quando l'utente dice **«genera l'IPA
e pubblicalo su App Store»**. Per decisione dell'utente, il risultato richiesto è
un IPA di produzione caricato su App Store Connect. **Invio alla revisione e
rilascio restano manuali.** Non creare versioni Store, modificare descrizioni,
assegnare tester, inviare a Beta App Review o abilitare distribuzioni automatiche.
Eventuali gruppi interni già configurati da Apple con accesso automatico alle
nuove build conservano il comportamento impostato nel portale.

La cartella `release/` si può copiare nei progetti Flutter iOS della stessa
famiglia. Tutte le differenze tra app vanno in **`release/appstore.json`**.
Gli script non contengono nomi, bundle ID o credenziali specifici di SagaID.

## Comandi

Eseguire dalla radice del progetto. Ogni comando termina con errore se una fase
necessaria fallisce; non proseguire ignorando il codice di uscita.

```sh
bash release/appstore doctor   # controlli locali, nessuna richiesta Apple
bash release/appstore setup    # installa Fastlane nelle cartelle ignorate di release/
bash release/appstore check    # legge app e build su Apple, nessuna modifica remota
bash release/appstore build    # test, archivio, firma, export e verifica IPA
bash release/appstore export   # riprende solo l'export di un archivio già compilato
bash release/appstore upload   # carica l'ultimo IPA verificato, senza ricompilarlo
bash release/appstore publish  # build + upload
bash release/appstore status   # legge lo stato della build su Apple
bash release/appstore package  # esporta il kit, senza chiave privata o dipendenze
```

`build`, `export` e `publish` possono creare/aggiornare certificati e profili attraverso
la firma automatica Xcode. Solo `upload` e `publish` caricano un binario.
Non usare lo script storico `export_sagaid.command`: la sua configurazione
`release-testing` serve alla distribuzione ad hoc.

## Prima configurazione

Sul Mac servono Xcode con gli strumenti da riga di comando e le componenti iOS
installate, Flutter compatibile con il progetto, Ruby >= 3.3 e Bundler.
Il progetto usa la versione Fastlane fissata in `Gemfile` e `Gemfile.lock`;
`setup` non installa gem nel Ruby di sistema. Conservare il lockfile nel repository.
Non aggiornare le dipendenze durante una pubblicazione senza necessità.

L'account Apple Developer deve essere attivo, con accordi richiesti già accettati.
L'app deve già esistere in App Store Connect con il bundle ID corretto. Per il
solo caricamento basta una chiave con ruolo **Developer**; questo non garantisce
automaticamente il diritto di creare ogni certificato di distribuzione.

Nel JSON compilare:

| Campo | Valore da impostare per l'app |
| --- | --- |
| `app_name` | Nome leggibile dell'app |
| `bundle_id` | Bundle ID del target principale, già presente su Apple |
| `team_id` | Team Apple Developer di 10 caratteri, distinto dall'Issuer ID |
| `apple.key_id` | Key ID di App Store Connect |
| `apple.issuer_id` | Issuer ID della chiave del team; `null` per una chiave personale |
| `apple.key_file` | Percorso del file `.p8`, anche con `~`, fuori dal repository |
| `apple.signing_auth` | `api_key` per la chiave del team; `xcode_account` per usare l'account già configurato in Xcode per la firma |
| `project.workspace` | Percorso relativo del workspace Xcode |
| `project.scheme` | Scheme condiviso che include l'app e le estensioni |
| `project.configuration` | `Release` oppure `Release-<flavor>` |
| `project.pubspec` | Percorso relativo del pubspec; esecuzione Flutter dalla radice del progetto |
| `project.flutter_args` | Argomenti Flutter aggiuntivi, es. `["--flavor", "prod", "--target", "lib/main_prod.dart"]` |
| `targets` | Bundle ID del principale e di **tutte** le estensioni `.appex`, con `app_groups` attesi (`[]` se assenti) ed eventuali `capabilities`, es. `["PUSH_NOTIFICATIONS"]` |
| `production_checks` | File e regex che verificano ambiente di produzione e altre condizioni proprie dell'app |
| `quality_commands` | Comandi necessari prima della release, ciascuno come array di argomenti, senza sintassi di shell |

Le variabili `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_FILE` possono sovrascrivere i
tre valori delle credenziali. Il file `.p8` resta sul Mac: non copiarlo nella
cartella `release/`, non inserirlo nel JSON e non stamparlo nei log. Key ID,
Issuer ID e percorso non sono la chiave privata e possono stare nella configurazione.
La stessa chiave del team può essere riutilizzata per le altre app accessibili.

Una chiave personale non può essere passata ai parametri di autenticazione della
firma Xcode che richiedono l'Issuer ID: impostare `signing_auth: "xcode_account"`
e predisporre l'account Apple in Xcode. L'upload continua a usare la chiave API.

Il record numerico dell'app viene individuato dal bundle ID tramite Apple: non
serve copiarne l'ID a mano. `check` conferma accesso all'app e lettura delle build
e, se la chiave lo permette, legge identificatori, capability e certificati;
la reale autorizzazione al caricamento si verifica solo durante l'upload.

## Firma: preparazione una tantum

Registrare gli identificatori di app ed estensioni nel team Apple Developer,
abilitare le capability necessarie e associare gli App Group ai target corretti.
Il progetto Xcode deve essere predisposto per la firma automatica. La procedura
passa `-allowProvisioningUpdates` e le credenziali a **archive ed export**.

Per SagaID gli identificatori sono `uncom.saga.id` e `uncom.saga.id.widgets`,
con App Group `group.com.saga.id`. Il target principale usa anche Push
Notifications. La configurazione Apple del widget è descritta in
`docs/ios_widgets.md` nel progetto SagaID.

Se la chiave Developer non può creare i certificati richiesti, le possibilità sono:

1. predisporre certificati e relative chiavi private nel Portachiavi del Mac,
   con i profili App Store per app ed estensioni;
2. usare un account Xcode con i permessi di firma necessari e impostare
   `apple.signing_auth` a `xcode_account`; per la firma cloud verificare anche
   il permesso **Access to Cloud Managed Distribution Certificate**;
3. far predisporre la firma o i permessi appropriati dall'Admin/Account Holder.

Il `.p8` autentica verso Apple; non è il certificato che firma l'app. Non revocare
certificati esistenti, sostituire identità di team o cambiare capability per
aggirare un errore. `security find-identity -v -p codesigning` aiuta la diagnosi,
ma zero identità nella sessione non dimostra l'assenza di firma cloud o di identità
in un altro Portachiavi. La prova definitiva è l'export firmato.

## Procedura per l'agente

1. Leggere questo documento e il JSON. Se la richiesta è solo di configurazione
   o diagnosi, fermarsi ai controlli senza upload. Una richiesta esplicita come
   «genera l'IPA e pubblicalo» autorizza build e caricamento per questa app:
   non aggiungere una richiesta di conferma finale.
2. Leggere `git status --short`, la versione nel pubspec e lo stato precedente in
   `build/appstore/latest.json`, se presente. Rispettare le modifiche locali
   dell'utente, che fanno parte della build richiesta; non fare reset, checkout,
   commit o push automatici. Segnalare problemi concreti, non bloccare solo perché
   la working tree è modificata.
3. Eseguire `doctor`, `setup` se necessario e `check`. Risolvere gli errori
   deterministici. Chiedere solo i dati che mancano o le decisioni realmente
   necessarie. Non stampare token o chiavi e non incollarli in chat.
4. Verificare che il numero di versione del pubspec sia quello voluto. Non
   incrementare automaticamente la versione commerciale. Per una nuova richiesta
   completa eseguire `publish`; per riprendere un IPA già generato eseguire
   `upload`. Non usare `publish` come tentativo cieco dopo un upload interrotto.
5. Se l'ambiente impedisce accesso alla rete, al Portachiavi o scrittura nelle
   cache Flutter/Xcode, richiedere l'escalation del solo comando necessario tramite
   lo strumento di esecuzione. Non spostare la chiave nel repository e non scambiare
   un limite del sandbox per un errore del progetto. Un blocco effettivo va riportato.
6. Dopo l'upload controllare `status`. Se Apple sta elaborando, attendere circa
   30 secondi e ricontrollare, aggiornando l'utente durante l'attesa. Evitare loop
   indefiniti: dopo circa 15 minuti si può concludere dichiarando **caricamento
   accettato, elaborazione ancora in corso**, con il comando per ricontrollare.
7. Nel risultato indicare versione, build, percorso IPA, link alla build/app e stato
   reale Apple. Solo `VALID` prova il completamento dell'elaborazione. Non dire
   «app pubblicata sullo Store»: revisione e rilascio sono manuali.

## Cosa fa la build

La versione viene dal pubspec, nel formato `x.y.z+N`. Il numero di build è almeno
`N`, superiore ai numeri interi già presenti su Apple e alle prenotazioni locali.
Le build remote vengono lette anche quando non sono ancora valide. Una numerazione
remota non intera richiede una decisione esplicita: non viene troncata.
Il pubspec non viene modificato; numero e versione vengono passati a Flutter e
Xcode. Le estensioni devono derivarli da `FLUTTER_BUILD_NAME/FLUTTER_BUILD_NUMBER`
come il target principale; un disallineamento viene rilevato nell'IPA finale.

La procedura verifica i controlli di produzione, esegue `flutter pub get` e i
comandi di qualità, prepara Flutter e compila con Xcode. Esporta con metodo
`app-store-connect`, senza l'opzione che limita la build a TestFlight interno.
App e widget vengono verificati per firma, team, versione, numero di build,
profili App Store non scaduti, App Group e ambiente push di produzione.

Ogni esecuzione conserva in `build/appstore/<versione>-<build>/` archivio con dSYM,
opzioni di esportazione, IPA e `manifest.json`. `latest.json` punta logicamente
all'ultima esecuzione e contiene hash SHA-256 dell'IPA, commit, elenco modifiche
locali e stato dell'upload; non contiene credenziali. La verifica dell'hash impedisce
di caricare un file sostituito dopo la build. Conservare gli artefatti necessari
prima di `flutter clean`, che può cancellare `build/`.

Un lock impedisce due pubblicazioni concorrenti nello stesso checkout. Su Mac
diversi non c'è un lock distribuito: eseguire un solo caricamento per app alla
volta. Se un'altra macchina usa lo stesso numero, risolvere la collisione leggendo
Apple e generando una nuova build; non alterare manualmente l'IPA.

## Recupero degli errori

| Situazione | Azione |
| --- | --- |
| Test o archive falliti | Risolvere l'errore e ripetere `build` o `publish`; la build precedente resta tracciata |
| Archive riuscito, export fallito | Risolvere il problema di firma, eseguire `export`, poi `upload`; si mantengono archivio, versione e build |
| IPA pronto, upload non iniziato | `upload` usa il file e il numero già salvati |
| Interruzione durante upload | `status` cerca esattamente versione e numero su Apple; se esistono non ricaricare |
| Stato locale `uploading`, build ancora assente | Attendere la propagazione Apple e leggere il log dell'errore; non considerare una prima risposta vuota prova di mancato invio |
| Mancato invio chiarito dopo le verifiche | `bash release/appstore upload retry:true` riusa lo stesso IPA, verificandone l'hash |
| Upload già accettato, build ancora assente via API | Attendere e usare `status`; l'upload non viene ripetuto |
| Apple restituisce `FAILED` o `INVALID` | Leggere il motivo su Apple e correggere prima di produrre una nuova build |
| Export compliance mancante | Riportarlo all'utente; non inventare dichiarazioni sull'uso della crittografia |
| Firma non autorizzata / accordi mancanti | Riportare l'esatto blocco e la configurazione da completare; non revocare certificati |

Se la chiave API riceve `Cloud signing permission error` e sul Mac è già presente
un account Xcode autorizzato, è possibile usare `apple.signing_auth: "xcode_account"`
e riprendere con `export`. L'upload continua a usare la chiave API. Conservare
questa scelta nel JSON se la verifica riesce: non ricompilare l'app solo per
cambiare il metodo di autenticazione della firma.

Il comando di upload usa Fastlane con `skip_submission: true` e nessuna
distribuzione. Lo stato Apple viene poi letto separatamente, così un timeout di
elaborazione non causa un secondo invio. Prima che compaia il record `builds`,
`status` controlla anche `buildUploads`: mostra stato della consegna, errori e
avvisi Apple, salvandoli nel manifest. Una consegna già presente impedisce un
secondo upload anche durante questa fase. Se `latest.json` viene perso, recuperare
il `manifest.json` dell'esecuzione esatta e ripristinarlo come `latest.json`, poi
usare `status`. Non scegliere un IPA soltanto perché è il più recente sul disco.

## Copia negli altri progetti

Dal progetto già configurato si può installare direttamente il kit:

```sh
bash release/appstore install /percorso/dell-altra-app
```

Il comando copia i soli file necessari e aggiunge il richiamo a `AGENTS.md`,
preservando le istruzioni già presenti. Se esiste già una cartella `release/`,
si ferma senza sovrascriverla. Dopo l'installazione basta modificare il JSON
dell'altra app ed eseguire `doctor`, `setup`, `check` nella sua radice.

`bash release/appstore package` genera **`build/appstore-kit.tar.gz`** con i soli
file necessari, incluso il JSON configurato. Estrarlo nella radice dell'altro
progetto. L'archivio non include la chiave `.p8`, gli IPA, le dipendenze installate
o le istruzioni `AGENTS.md` del progetto di origine.

Per installare da archivio con integrazione automatica di `AGENTS.md`, estrarlo
in una cartella temporanea e usare il comando `install` da quella copia.

In alternativa, per una copia manuale:

1. Copiare `release/`, includendo i file nascosti e il lockfile ma escludendo
   `vendor/`, `.bundle/`, `.bundle-user/`, log e report generati.
2. Modificare solamente `release/appstore.json` con bundle, team, target, App Group,
   percorsi, flavor e controlli di produzione dell'altra app. Se non ha widget,
   lasciare in `targets` solo il target principale. Gli script restano identici.
3. Inserire nel relativo `AGENTS.md`, senza sovrascrivere istruzioni preesistenti:

   > Per generare e caricare IPA su App Store Connect, seguire `release/README.md`
   > e `release/appstore.json`. «Pubblica» significa solo upload: revisione e
   > rilascio restano manuali.

4. Eseguire `doctor`, `setup`, `check`. La preparazione una tantum di app,
   identificatori e capability sul portale Apple resta necessaria per ogni app.

Il contratto supportato è un progetto Flutter nella radice, con workspace iOS,
firma automatica e app/estensioni `.appex`. App native non Flutter, app Watch
incorporate, firma manuale, monorepo con root diverse o pipeline custom richiedono
un adattamento del pacchetto: non basta cambiare il bundle ID.

## Verifica del pacchetto

```sh
ruby release/tests/release_test.rb
bash -n release/appstore
bash release/appstore doctor
bash release/appstore check
```

I test verificano numerazione, stato dei caricamenti, ripresa dopo errori e rifiuto
di firme/configurazioni non coerenti, senza caricare binari. Un upload reale e
una compilazione firmata vanno effettuati solo in occasione di una richiesta
di build/caricamento, non per collaudare la sola configurazione.

## Riferimenti

- [Apple: caricamento delle build e ruoli ammessi](https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds/)
- [Apple: chiavi App Store Connect](https://developer.apple.com/help/app-store-connect/get-started/app-store-connect-api/)
- [Apple: provisioning App Store](https://developer.apple.com/help/account/provisioning-profiles/create-an-app-store-provisioning-profile/)
- [Apple: firma cloud e permessi](https://developer.apple.com/videos/play/wwdc2021/10204/)
- [Apple: stato delle consegne buildUploads](https://developer.apple.com/documentation/appstoreconnectapi/get-v1-apps-_id_-builduploads)
- [Fastlane: upload e skip_submission](https://docs.fastlane.tools/actions/upload_to_testflight/)
- [Fastlane: configurazione con Bundler](https://docs.fastlane.tools/getting-started/ios/setup/)
