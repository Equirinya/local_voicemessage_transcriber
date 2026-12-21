# Store listing

Copy-paste texts and answers for App Store Connect and the Play Console.
Limits are in brackets. Images come from `tool/screenshots.sh`.

## English

**Name** (both stores, 30)

    Voice Message Transcriber

**Subtitle** (App Store, 30)

    Voice to text, fully offline

**Short description** (Google Play, 80)

    Transcribe voice messages and audio files on your device. Offline and private.

**Promotional text** (App Store, 170)

    Read your voice messages instead of listening to them. Transcription runs entirely on your device.

**Keywords** (App Store, 100)

    speech,text,audio,transcript,transcription,memo,dictation,recording,private,local,read,notes

**Description** (both stores, 4000)

    Voice Message Transcriber converts voice messages and other audio files into text. Transcription runs entirely on your device, so your audio and text are never uploaded.

    Features
    • Share a voice message from your messenger or open an audio file
    • Follow the text word by word during playback
    • Tap a word to jump to that point in the recording
    • Playback at 1.5x or 2x speed
    • Three quality levels: Base, High and Ultra
    • Up to 25 languages, depending on the model

    Privacy
    No account, no cloud, no ads and no tracking.

    Note
    On first use, the app downloads a speech model (about 340 MB, Wi-Fi recommended). After that, transcription works offline.

**What's new** (App Store 4000, Google Play 500)

    First release.

## Deutsch

**Name** (30)

    Voice Message Transcriber

**Untertitel** (App Store, 30)

    Sprachnachrichten als Text

**Kurzbeschreibung** (Google Play, 80)

    Sprachnachrichten und Audiodateien direkt auf dem Gerät transkribieren. Privat.

**Werbetext** (App Store, 170)

    Sprachnachrichten lesen statt anhören. Die Transkription läuft vollständig auf deinem Gerät.

**Keywords** (App Store, 100)

    sprache,audio,transkription,transkribieren,umwandeln,diktat,aufnahme,memo,privat,lokal,lesen

**Beschreibung** (beide Stores, 4000)

    Voice Message Transcriber wandelt Sprachnachrichten und andere Audiodateien in Text um. Die Transkription läuft vollständig auf deinem Gerät, Audio und Text werden nicht hochgeladen.

    Funktionen
    • Sprachnachricht aus dem Messenger teilen oder eine Audiodatei öffnen
    • Beim Abspielen Wort für Wort mitlesen
    • Ein Wort antippen, um zu dieser Stelle zu springen
    • Wiedergabe mit 1,5- oder 2-facher Geschwindigkeit
    • Drei Qualitätsstufen: Base, High und Ultra
    • Bis zu 25 Sprachen, je nach Modell

    Datenschutz
    Kein Konto, keine Cloud, keine Werbung, kein Tracking.

    Hinweis
    Beim ersten Start lädt die App ein Sprachmodell herunter (etwa 340 MB, am besten im WLAN). Danach funktioniert die Transkription offline. Die App selbst ist auf Englisch.

**Neuigkeiten** (App Store 4000, Google Play 500)

    Erste Version.

## Links

| Field | Value |
| --- | --- |
| Website / Marketing URL | https://equirinya.github.io/local_voicemessage_transcriber/ |
| Support URL (App Store) | https://equirinya.github.io/local_voicemessage_transcriber/#support |
| Privacy policy | https://equirinya.github.io/local_voicemessage_transcriber/privacy.html |
| Contact email | equirinya@gmail.com |

## Images

| Slot | Folder in `screenshots/<en or de>/framed/` |
| --- | --- |
| App Store, iPhone with Dynamic Island, medium (required) | `appstore_iphone_6_3` |
| App Store, iPhone with Dynamic Island, large (optional) | `appstore_iphone_6_9` |
| App Store, iPad 13" (required) | `appstore_ipad_13` |
| Google Play, phone (required) | `playstore_phone` |
| Google Play, 7" and 10" tablet | `playstore_tablet` |
| Google Play, feature graphic (required) | `playstore_feature_graphic.png` |
| Google Play, app icon (required) | `screenshots/playstore_icon.png` |

The App Store takes its icon from the build. Apple will also require iPhone Duo screenshots from
April 2027 for apps built with the iOS 27.1 SDK or later.

## Questionnaires

Suggested answers for the app as it is now. Check them when you fill in the forms; they are your
declarations.

| Question | Answer |
| --- | --- |
| Price | Free |
| Category | App Store: Productivity (second: Utilities). Google Play: Productivity |
| App Store privacy | Data Not Collected |
| Google Play data safety | No data collected, no data shared |
| Account deletion URL (Google Play) | Not needed, the app has no accounts |
| Ads | No |
| App access / sign-in (both) | All features available without sign-in |
| Age rating | "No"/"None" to all content questions |
| Target audience (Google Play) | 13 and over, so the families policy doesn't apply |
| News, health, finance, government app | No |
| Encryption (App Store) | Only standard HTTPS, so exempt |
| Content rights (App Store) | Contains third-party content (the speech models); their licences allow it |

**Notes for App Review**

    No account is needed. On first launch the app downloads its default speech model (about 340 MB, Wi-Fi recommended); please wait until it is done. Then tap Select File and choose any audio file with speech, or share an audio file to the app from the share sheet (e.g. from Files or Voice Memos). The app transcribes it on the device. It does not record audio or use the microphone; the microphone text is there only because the audio player library it uses can also record.

## Before submitting

- [ ] **Apple Developer:** App Group `group.de.equirinya.chatTranscribeShorten`; App IDs `de.equirinya.chatTranscribeShorten` and `de.equirinya.chatTranscribeShorten.ShareExtension`, both with App Groups (that group); one App Store profile for each (steps at the top of `ios.yml`).
- [ ] **GitHub variables**, none are set yet: `FLUTTER_VERSION`, `ANDROID_BUNDLE_ID`, `KEY_ALIAS`, `BUNDLE_ID`, `PROVISIONING_PROFILE_NAME`, `PROVISIONING_PROFILE_NAME_SHARE`, `DEPLOYMENT_TARGET` (`16.0`).
- [ ] **GitHub secrets** still missing: `BUILD_PROVISION_PROFILE_BASE64`, `BUILD_PROVISION_PROFILE_SHARE_BASE64`, `GOOGLE_PLAY_SERVICE_ACCOUNT_JSON`, `KEYSTORE_BASE64`, `KEYSTORE_PASSWORD`, `KEY_PASSWORD`.
- [ ] **iOS sharing:** built but never run. Try sharing a WhatsApp voice message and a Voice Memo on an iPhone before release.
- [ ] Upload the first Android bundle by hand in the Play Console (see `android.yml`).
- [ ] Once live: put the store links into `docs/index.html`.
