# Muesli

Always-on meeting notes for one Mac. No calendar: a meeting is "another app is using the
microphone". Works the same for Zoom, Meet in any browser, Slack huddles, Teams, FaceTime,
WhatsApp, or anything else.

## What it does

1. **Detects**: polls Core Audio every 2 s for processes with a running input stream.
   Mic busy for 3 s starts a recording; mic free for 20 s stops it.
2. **Records** two aligned tracks: your microphone, and system audio (everyone else) through
   a Core Audio process tap. Nothing joins the call; no bot.
3. **Transcribes** with Deepgram (`nova-3`, multilingual English/Spanish, diarized). The mic
   track is you; remote speakers are split apart by voice.
4. **Summarizes** with the `claude` CLI, which also titles the meeting and names speakers when
   the transcript makes names clear.
5. **Writes** `~/Documents/Meetings/YYYY-MM-DD HH.mm Title.md`: summary, decisions, action
   items, full transcript.

Recordings under 90 s get no note; they are marked `discarded` but stay on disk
(`deleteDiscarded` in settings changes that). If the summary cannot be written yet, a
transcript-only note appears straight away and is replaced once the summary succeeds.
In-person meetings: menu → **Start Recording Now**.

## Sorting by company

`categories` in settings lists the companies / contexts, each with a `hint` describing what
belongs there. With it set, the summary step also picks one, and the note goes to
`<notesDir>/<Company>/` (transcript in `<Company>/Transcripts/`) with `company:` in its front
matter. Unclear meetings go to `Unsorted`. Menu → a recent meeting → **Move to …** corrects a
wrong pick. Better hints (people, projects, typical topics) mean better sorting; no rebuild
needed. `Muesli --sort-existing` sorts finished meetings that have no company yet.

## Where your data goes

Recordings, transcripts and notes are stored on your Mac. Two outside services see parts of
them:

- **Deepgram** receives the audio of each meeting, to transcribe it.
- **Anthropic** receives the transcript, through the `claude` CLI, to write the summary.

## Requirements

- Apple silicon Mac, macOS 14.4 or later
- Apple's Command Line Tools: `xcode-select --install`
- ffmpeg: `brew install ffmpeg`
- A [Deepgram](https://console.deepgram.com) API key (paid service)
- [Claude Code](https://claude.com/claude-code) (the `claude` command), logged in. Without it
  you get transcript-only notes.

## Setup

```bash
./install.sh
```

Then, once:

- Approve the macOS prompts: Microphone, System Audio Recording, Documents folder, Notifications.
- Menu-bar icon → **Set Deepgram API Key…** (key from console.deepgram.com).
- `claude` must be logged in for summaries: run `claude` in a terminal, then `/login`.

Reinstalling after a code change re-signs the app, so macOS may ask for the permissions again.

Muesli records every call on this Mac without telling the other side. Whether that needs the
other participants' consent depends on where you and they are; that is on you to check.

## Where things are

| What | Where |
| --- | --- |
| Notes | `~/Documents/Meetings/`, or `~/Documents/Meetings/<Company>/` with `categories` set |
| Transcripts, one file per meeting | `Transcripts/` next to the notes (same file name as the note; `transcriptFile`, `transcriptInNote` in settings) |
| Audio, raw transcript JSON | `~/Library/Application Support/Muesli/recordings/<id>/` |
| Settings | `~/Library/Application Support/Muesli/config.json` (re-read when the menu opens) |
| Log | `~/Library/Logs/Muesli.log` |
| Deepgram key | login keychain, service `Muesli`, account `deepgram` |

Settings worth knowing: `ignoreBundleIDs` (apps whose mic use is not a meeting, e.g. a
dictation tool), `minDurationSec`, `stopGraceSec`, `language` / `languageHints`, `keepAudio`,
`myName`, `summaryModel`.

If a step fails (offline, no key, `claude` logged out) the recording stays queued and is
retried every 10 minutes, at launch, and from **Retry Now**.

## Diagnostics

```bash
~/Applications/Muesli.app/Contents/MacOS/Muesli --mic-users
```

Lists every process using a microphone right now and whether it counts as a meeting.

## Remove

```bash
./uninstall.sh
```

## License

MIT, see [LICENSE](LICENSE).
