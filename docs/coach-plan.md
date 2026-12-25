# Coach, phase 1: see how you talk, and prove a habit stuck

Status: **built** on `feat/coach`, 2026-10-28, not yet released. Design: the
"Reimagined" page of the Orttaai Coach canvas
(https://claude.ai/artifact/RKkTB8p6yovmjjzh5EciMC). Phase 1 has no models:
everything is counted. Checked by rendering Today, Proof and the weekly card
from a copy of a real 3,361-dictation history: counting it all took 1.2 s
off the main thread, and each snapshot about 35 ms. First run and Settings ›
Coach were built but not rendered.

## Goal

Orttaai reads the dictations it already keeps, works out how the person talks
to AI, to people and when writing, and shows it as a voice shape. They can
start a habit on any counted measure, and Coach checks it on their real
dictations, with a fair comparison, until it can say whether it worked.

Done means:

- A **Coach** page in the sidebar. Opening it hides the main sidebar, shows
  Coach's slim rail and a floating glass tab bar with **Today** and **Proof**.
  Path, Studio, Scene and Cast arrive in phase 2.
- **Today**: the voice shape for Talking to AI, Talking to people and Thinking
  and writing, drawn over the shape from 4 weeks before, with one line on what
  moved most. Also this week's focus (the measure with most room, with Start
  this habit), the days you dictated this week, and "Caught in the wild" (the
  best recent dictation for your current habit).
- **Proof**: every habit as an experiment, with 20 dictations before against
  20 since as dots, the before and after numbers, a status (Watching, Working,
  Not moving) and, in the header, how much the skills you didn't practise
  moved.
- **Empty states**: Today draws the shape in as dictations arrive (it needs
  30), and Proof shows three habits picked from the person's own data.
- **First run**, three of the five designed steps: what Coach found, which apps
  it may read, and your first shape. The coach and model steps come in phase 2.
- **Weekly card**: the portrait card from the canvas, shared through the
  existing Milestones share sheet. It shows numbers only.

## Privacy rule

- Coach reads transcripts on this Mac only and stores no text of its own. Its
  tables hold numbers keyed by the dictation's id.
- Quotes ("Caught in the wild", the best example) are read live from the
  `transcription` table. Deleting a dictation deletes its metrics and its
  quote.
- Share cards never show dictated text, as for Milestones.
- Coach data is local and not synced in phase 1.
- Apps switched off in first run or Settings are never read.

## Counting the same way as Orttakey

Orttakey's Coach counts are pure Foundation code in its app target
(`orttakey/App/Coach/CoachStats.swift:59-198`, `CoachLessons.swift:67-126`),
and nothing tests them. Phase 1 moves them into a new package both apps can
use. Orttakey switches to it later, as a separate task in its own repo.

Rules ported exactly, with tests pinning each one:

- Every count reads the raw transcript (`rawText ?? text`), since Polish and
  the disfluency cleaner remove fillers. Rows from before `v18_raw_transcript`
  have only `text`, so their filler counts are marked lower-bound and left out
  of filler baselines.
- Words are whitespace-separated tokens. Edit commands don't count.
- um and uh: `\b(?:u+m+|u+h+m*|e+r+m+|h+m+)\b`, case-insensitive. The rate is
  per 100 words, and the goal is 1.0.
- Phrase fillers: "you know" (unless followed by what, how, that, why, when,
  where, who or if), "I mean", "like" next to a comma, "basically", "actually".
- Pace: words per minute of recording, only for at least 10 words and 5
  seconds. The typical pace is the median (`sorted[count/2]`) and the fast
  pace is the 75th percentile, which needs 4 or more paced dictations.
- Sentences: Orttakey's `Paragrapher.sentences` splitter, copied into the
  package. A sentence ends at `.`, `?` or `!` followed by a space or the end of
  the text, and the next character must be uppercase, a digit, a quote or `(`.
  The measures are the median and the longest sentence.
- Repeats: `\b(\w+)[\s,]+\1\b`, case-insensitive.
- Focus scores, used to pick this week's focus:
  - fillers: rate / 1.0, when the rate is above 1.0;
  - sentences: 0.9 × max(median / 14, longest / 40), when the median is above
    14. Orttakey also fires on one 40-word sentence; over 28 days of heavy
    dictation that almost always happens, so the Mac needs the typical
    sentence to run long too;
  - pace: 0.8 × fast pace / 160.

New on the Mac, where Orttakey has no equivalent:

- **Polish fixes**: the share of dictations where Polish or the dictionary
  changed more than 15% of the words (a word-level edit distance between
  `rawText` and `text`). This is a hint that the speaker restructures out loud.

## Ways of talking

`CoachMode` is `ai`, `people`, `writing` or `elsewhere`. It comes from
`targetAppBundleID` through a built-in table:

- **ai**: Claude, Codex, ChatGPT, Cursor, Windsurf, VS Code, T3 Code, cmux,
  Orttaai's own Chat AI, and terminals, because Claude Code and Codex CLI run
  there.
- **people**: Slack, Mail, Messages, WhatsApp, Telegram, Discord, Teams,
  Outlook.
- **writing**: Notes, Pages, Obsidian, Word, Notion, Bear.
- **elsewhere**: browsers, unknown apps, and dictations from Orttakey, which
  never knows the app.

The person can move any app between modes or switch it off, in first run step
2 and in Settings › Coach. "Elsewhere" is counted in the all-modes totals but
gets no shape of its own.

## The voice shape

The shape has six axes, the same in every mode so the shapes compare. Each
axis is scaled 0–1 by a fixed, documented function, where 1 is best:

| Axis | From | Full marks |
|---|---|---|
| Fewer fillers | um and uh per 100 words | 0 |
| Clean phrases | phrase fillers per 100 words | 0 |
| Pace | typical wpm | 130–160 |
| Short sentences | median sentence length | 14 words or fewer |
| No repeats | repeats per 100 words | 0 |
| Said it clearly | 1 − share needing Polish fixes | 1 |

"Now" is the last 28 days and the ghost outline is the 28 days before that,
for each mode. An axis needs at least 8 dictations in the window, otherwise it
shows as not yet known (the empty Today design). Phase 2 adds the judged axes
from the design (task first, context, finish line, ask first) once the judge
model is in.

## Habits and proof

- A habit is a measure plus a mode (or all modes).
- **Baseline**: the 20 dictations in that mode before the habit started.
- **Since**: the next 20, after which it settles. A habit can run longer, with
  rolling windows of 20.
- **Status**:
  - **Watching** while there are fewer than 20 dictations since it started.
  - **Working** when a seeded bootstrap of the median change (1,000 resamples)
    has a 90% interval that excludes zero in the good direction, and the change
    beats the control drift.
  - **Not moving** otherwise.
- **Control drift**: for the same windows, the median change of the measures
  not under any habit, shown as "Skills you didn't practise moved +2%".
- **Caught in the wild**: the most recent dictation since the start that meets
  the habit, with at least 12 words, quoted from `transcription`.

## Pieces

| Piece | File(s) | Notes |
|---|---|---|
| Package | `LocalPackages/CoachCore` | macOS 14 / iOS 17, Foundation only. `CoachMeasures`, `CoachSentences` (the Paragrapher copy), `CoachMode` plus the app table, `VoiceShape`, `HabitVerdict`. Tests for every rule above. |
| Store | `Data/DatabaseManager.swift` migration `v22_coach` | `coach_metric(transcriptionId PK → transcription ON DELETE CASCADE, metricsVersion, mode, words, umUh, phraseFillers, wpm, sentences, medianSentence, longestSentence, repeats, polishChangeRatio, rawKnown)`, `coach_habit(id, measure, mode, startedAt, status, closedAt)`. |
| Backfill | `Core/Coach/CoachIndexer.swift` | Off the main thread, in batches of 500. It recomputes rows whose `metricsVersion` is old, writes new rows as dictations land, and catches up after `cloudSyncDidComplete`. |
| Center | `Core/Coach/CoachCenter.swift` | Main-actor state the UI reads. It follows the `MilestoneCenter` pattern: watch transcriptions, evaluate off the main thread, publish the profile, shapes and habit verdicts. |
| Settings | `Data/AppSettings.swift` | `coachEnabled`, `coachAppOverrides` (bundle id → mode or off), `coachFirstRunDone`. |
| Navigation | `UI/Home/HomeNavigation.swift`, `HomeShellView.swift` | `HomeSection.coach`. While it's selected, the split view goes `.detailOnly` and Coach draws its own rail. |
| Shell | `UI/Coach/CoachShellView.swift`, `CoachRail.swift`, `CoachTabBar.swift` | Glass tab bar (`.glassEffect` on macOS 26, a thin material before it), with Today and Proof. |
| Today | `UI/Coach/CoachTodayView.swift`, `VoiceShapeView.swift` | The shape is a SwiftUI `Shape` with a ghost outline, a lens picker and axis labels. Plus the focus card, the week strip and Caught in the wild. |
| Proof | `UI/Coach/CoachProofView.swift` | Featured habit with dot strips, habit cards, the control-drift header with an ⓘ, and the empty state. |
| First run | `UI/Coach/CoachWelcomeView.swift` | Steps 1, 2 and 5. Skip goes straight to Today. |
| Weekly card | `UI/Milestones/ShareCards/CoachWeekCard.swift` | A new share subject, `.coachWeek`, in the existing sheet. |
| Settings page | `UI/Settings/CoachSettingsView.swift` | Coach on or off, and apps by mode. ⓘ instead of descriptions. |

## Order of work

1. **CoachCore** with tests. Port the rules and add golden fixtures (about 40
   real-looking transcripts with expected counts). No app changes yet.
2. **Modes** and the app table, with tests, plus the override setting.
3. **Store and backfill**: migration `v22_coach`, the indexer and its tests.
   This includes cascade on delete, a `metricsVersion` bump to recompute, sync
   catch-up, and a bootstrap test against a database with 500,000 words so the
   backfill stays off the main thread and quick.
4. **Center**: profile, shapes, focus and habit verdicts, with tests for the
   windows, the 8-dictation minimum, the bootstrap (seeded) and control drift.
5. **UI**: the shell, Today, Proof, the empty states, first run and the weekly
   card. Each screen is rendered headlessly to PNG with `ImageRenderer` in a
   throwaway test and compared with the canvas.
6. **Settings › Coach**, then a Debug build on the real history, checked by
   eye.
7. **Release**: up to three What's New highlights in `WhatsNewCatalog.swift`,
   then the usual notarized release.

## Not in phase 1

Models, Studio, Reveal, Scene, Path, Cast, the Models page, judged axes,
personalities, voice, iCloud sync of Coach data, and Orttakey adopting
CoachCore.

# Phase 2: practice, coaches and models

Status: **built** on `feat/coach`, 2026-10-28, not committed. CoachCore's 36
tests pass and every app test target compiles; the app-hosted tests could not
run that night (see Testing note at the end).

## Goal

Practice one skill at a time, by voice or by typing, and get an honest score
straight after: counted measures plus a local judge answering one yes/no
question at a time, and a note in the voice of the coach you chose.

Done means:

- **Path**: four tracks (Prompting AI, Messages to people, Delivery,
  Explaining), each a path of skills. A skill is mastered after three reps
  that score 4 or more with its own check met; mastered skills not practised
  for 7 days come up for review.
- **Studio**: a focus mode with Speak and Type. Rep types: redo one of your
  own dictations, a drill with a constraint, and a 60-second brief. Speaking
  uses dictation's own microphone, engine and Polish, but nothing is pasted
  anywhere or saved to History, and dictation is held off while you practise.
- **Reveal**: a 1–5 score against your usual for that skill, your words before
  and after (for a redo), each check with the judge's answer and confidence,
  the counted measures, and the coach's note, which can be read aloud. Then
  Again, Make it a habit (Delivery skills, which map to a counted measure) or
  Next rep.
- **Cast**: five coaches (Mentor, Editor, Socratic, Drill sergeant, Peer),
  one per way of talking. A coach changes the words, never the score.
- **Models**: pick the coach model and the judge model from the models on
  your local server (Ollama or LM Studio). Without one, reps are still scored
  on the counted checks and the note comes from the coach's own lines.
- **First run** gains its two remaining steps: pick a coach, and the models.
- **Today** leads with today's rep; the week rings count reps.

## Rules

- **Score**: each check is worth 1 (yes or met), 0.5 (partly) or 0. The score
  is 1 + 4 × points ÷ checks, to one decimal. Checks the judge couldn't answer
  are left out, never guessed.
- **The judge** gets one question per call with the attempt, and must answer
  JSON `{"answer": "yes" | "partly" | "no", "confidence": 0–1}`. A reply that
  doesn't parse leaves that check unanswered.
- **The note** is at most 280 characters. Like Orttakey's CoachWriter, it is
  rejected if it contains a number Coach didn't give the model, and the
  coach's own line is used instead.
- **Privacy**: reps keep numbers and check results only. The attempt's text
  lives only on screen until you leave Reveal.
- Everything runs on this Mac; the local-only AI guard still applies.

## Not in phase 2

Roleplay scenes and voice partners, judged axes on the voice shape,
commitments on judged skills, Compare on my dictations, and iPhone sync of
Coach.

# Phase 3: scenes, judged habits, and a fair model choice

Status: **built** on `feat/coach`, 2026-10-28, not committed, with the same
testing caveat as phase 2.

## Goal

Practise with someone talking back, hold habits on any skill (not only the
counted ones), and choose the judge on evidence from your own dictations.

Done means:

- **Scene**: roleplay with a partner played by the coach model. Each track
  has scenes (an agent that asks what you left out, a client pushing for more
  scope, a teammate you need a review from, a newcomer you explain to). The
  partner replies in text, voice or both (a toggle), in the Mac's own voice.
  Hands-free: when voice is on, the partner answers after you finish each turn.
  A mood meter (pushing, weighing, agreed) moves with each reply, read from
  the partner model's own JSON. Ending the scene scores your turns together on
  the track's checks, plus whether you reached the scene's goal, and saves it
  as a rep.
- **Judged habits**: any skill can become a habit. For judged skills, Coach
  asks the judge about your real dictations in that way of talking: the 20
  before the habit started and each new one since, in the background, at most
  40 a day, cached so a dictation is judged once per question and model.
  Proof shows them like counted habits.
- **Compare on my dictations**: Models › Compare runs each installed model as
  judge on 20 of your recent dictations for one question, and shows how often
  each agrees with the others and how long an answer takes, so the faster
  model can be chosen when they agree.

## Rules

- The partner gets the scene's brief, your coach's style as a voice note,
  and the conversation so far; it must answer JSON
  `{"reply": "...", "mood": "pushing" | "weighing" | "agreed"}`. A reply
  that doesn't parse is shown as text with the mood unchanged.
- A scene ends when you end it, after 8 of your turns, or when the partner
  agrees and you've had your say. Its score uses the same rule as reps; the
  goal counts as one more check, judged.
- Judged dictations are kept as answers and confidences keyed to the
  dictation, deleted with it. No text is kept.
- Background judging only runs while the server is up and Orttaai is idle,
  and never more than 40 calls a day.

## Not in phase 3, and why

- **iPhone sync of Coach** needs new CloudKit record types in production and
  matching changes in Orttakey. Deploying a schema is outward-facing, so it
  waits for your go-ahead, and it's a change in two repos.
- **A neural voice** (Ollama's Phonon or Kokoro) instead of the Mac's own
  voice, once its local API can be verified on this Mac.

# Phase 4: judged axes and the monthly report

Status: **built** on `feat/coach`, 2026-10-28.

## Goal

Make the voice shape say how well you brief and ask, not just how cleanly
you speak, and give each month a report you can look back on and share.

Done means:

- **Judged axes.** Each way of talking has the six axes from the design,
  four judged by the local model and two counted:

  | Way of talking | Judged | Counted |
  |---|---|---|
  | Talking to AI | Task first, Context, Finish line, One ask | Said it clearly, Steady pace |
  | Talking to people | Ask first, When and why, Tone | Short sentences, Said it clearly, Steady pace |
  | Thinking and writing | Point first, One idea, Summary, Plain words | Fewer fillers, Short sentences |

  The All lens keeps the six counted axes, so it compares across ways of
  talking. A judged axis is the average answer (yes 1, partly 0.5, no 0) over
  the dictations judged in the window, and like a counted axis it needs 8.
  Focus picks and Delivery stay on the counted measures.
- **Judging for the shape** shares the background budget: habits first, then
  up to 12 dictations per judged axis in the last 28 days, then the 28 before.
  The busiest way of talking goes first, and axes take turns so they fill
  evenly. That is still at most 10 a pass and 40 a day, and only while the
  judge model is installed and Coach is idle. Answers are cached per
  dictation, question and model, as for habits.
- **Your month.** The Proof header opens a report for the calendar month,
  and you can step back to any earlier month you dictated in. It shows:
  - dictations, words, days dictated, and reps done that month;
  - the voice shape for the month over the month before, in any lens;
  - what moved: every axis with a change of 3 points or more, gains first;
  - practice: reps by track, skills mastered that month, and the best rep;
  - habits that ran that month, with where they stand;
  - the month's best moment: a dictation that met that month's top gain.
- **Monthly card.** The portrait share card, with numbers only and never
  anything you said, like the weekly card.

## Not in phase 4

A neural voice, iPhone sync, and preselecting the recommended models.

# The judge check (2026-10-28)

A live run showed the default judge, `gemma4:e2b`, answering no to almost
everything, so every judged score would have been wrong. Now a model is only
used as judge once it has passed Coach's judge check.

- **Examples**: `CoachCalibration.examples`, four dictations per question
  (two clearly yes, two clearly no), 52 in all. Bump `CoachCalibration.version`
  whenever they change so every model is graded again.
- **Pass**: at least 80% right (partly earns half), at least 70% on the yes
  examples *and* on the no examples, and an answer to at least 90% of them.
  A model that says the same thing to everything can't pass.
- **Choice**: grades are kept per model (`coachJudgeGrades`). Unless the person
  picked, both the judge and the coach use the best model that passed, then the
  fastest; with none, the insights model, untrusted.
- **Gate**: `CoachModels.judge` answers nil for a judge that hasn't passed, so
  reps, scenes, judged habits and judged axes fall back to counted checks.
  Grading and Compare ask models directly (`CoachModels.ask`).
- **When**: the judge in use is checked the first time it's seen; Models has
  Check my models for the rest, and first run offers it when the judge fails.

On this Mac's Ollama: gemma4:26b 98% (0.2 s), nimble 94% (0.4 s) passed;
gemma4:e2b 67% (said no too often), qwen3 1.7B and 0.6B and smollm2 said yes
to everything.

# Scenes as conversation (2026-10-28)

A spoken scene felt like filling in a form: press, talk, press, wait for
Polish, wait for the whole JSON reply, wait for the voice. The model was never
the slow part. Now:

- **Scene partner** is its own model job (`coachPartnerModel`, Cast › Models),
  falling back to the coach model. A quick one feels most like talking:
  Nemotron 3.5 Bolt E4B has its first sentence ready in 0.05 s once warm
  (gemma4:26b 0.16 s); cold it's 2.4 s (gemma 8 s), so the scene warms the
  model and the partner's voice while it opens.
- **The reply streams** as a chat (`CoachPartnerPrompt.chat`), shown as it's
  written, and `SentenceStream` hands each finished sentence to `CoachVoice`,
  which makes the next sentence's audio while the last one plays. The mood is
  a separate quick JSON question that never holds up the reply.
- **Hands-free** (on by default): the microphone opens when the partner stops,
  and `TurnDetector` ends your turn after 0.8 s of quiet once you've spoken.
  It learns the room's level first and gives up after 12 s of silence. Space
  or the mic cuts the partner off.
- **Raw words** go to the partner: a scene turn skips Polish. Scoring at the
  end still reads what you said.

## Setting Coach up (2026-10-28)

The first time Coach opens without its models, a card in What's New's style
walks through a scene in three pictures and ends on the setup:
`CoachModelSetupCenter` recommends models for this Mac's memory (Bolt as
scene partner everywhere; gemma4:26b as judge and coach with 48 GB or more,
else Bolt for every job), downloads what's missing through Ollama's
`/api/pull`, fetches Ola's voice, runs the judge check on the recommended
judge, and sets the jobs (partner fixed, coach and judge Automatic). Without
Ollama it offers to open it, or its download page. "Not now" or Done keeps it
from opening by itself again; Cast › Models › Set up models opens it on the
setup page, and the welcome's model step shows the same list. Models itself
is one card: a searchable dropdown per job.

## Polish pass (2026-10-28)

- **A voice for every partner.** Ola keeps the cloned Pocket TTS voice; Atlas,
  Dami, Priya and Sam speak in Phonon 31M voices by Gradium (Apache-2.0;
  Preston, Easton, Delia and Juniper from its catalogue). Phonon needs
  macOS 15; on 14 those four use the Mac's voice. One "Natural voices"
  download covers both models (about 700 MB, or 175 MB on top of Ola's).
- **Talking cuts in, on headphones.** When the output is Bluetooth or the
  headphone jack (`AudioOutputRoute`), the mic opens while the partner is still
  speaking and your first words stop them. On speakers the mic would hear the
  partner, so it waits and Space cuts in. The wait for you to speak, and the
  turn's time limit, count from when the partner stops; the quiet before you
  spoke is trimmed from the turn.
- **Turn timing in the log.** Each partner turn logs, from the end of yours:
  heard, first word, first sentence, first sound and reply done.
- **Setup tested against a stand-in Ollama** (`CoachModelSetupDownloadTests`):
  each missing model is pulled once, progress comes through, and a refused
  pull names the model and changes nothing.

## Testing note (2026-10-28)

From about 02:35, test runs started by `xcodebuild test` hung before
connecting. The test host stops in dyld's `open()` while it loads a library
from the build folder on MyExtSSD. This happens only when Xcode's test daemon
launches the host through launchd, and the committed phase 1 build hangs the
same way, so the cause isn't Coach's code.

Cause, found 2026-12-25: macOS was asking whether the Debug app may use files
on a removable volume, and a host started by launchd waits for the answer. A
host started from a terminal uses the terminal's access. `scripts/run_tests.py`
does the direct launch below for you.

Launching the built test host directly, with the same library paths and
injected libraries the runner uses, runs the whole suite. Phases 2 and 3
passed that way: 974 tests, 10 skipped, 0 failures. The recipe, with paths
relative to the task's `-derivedDataPath`:

```bash
B=<derivedData>/Build/Products/Debug
env CFFIXED_USER_HOME=<task folder>/test-home \
  XCTestBundlePath=Contents/PlugIns/OrttaaiTests.xctest \
  DYLD_INSERT_LIBRARIES="/usr/lib/libRPAC.dylib:$B/Orttaai.app/Contents/Frameworks/libXCTestBundleInject.dylib:/Applications/Xcode.app/Contents/Developer/usr/lib/libMainThreadChecker.dylib" \
  DYLD_LIBRARY_PATH="$B:/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib" \
  DYLD_FRAMEWORK_PATH="$B:$B/PackageFrameworks:/Applications/Xcode.app/Contents/SharedFrameworks:/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/Library/Frameworks" \
  "$B/Orttaai.app/Contents/MacOS/Orttaai" -ApplePersistenceIgnoreState YES
```

Build first with `xcodebuild ... build-for-testing`.

`CFFIXED_USER_HOME` gives the run a throwaway home with its own `Documents`
and preferences. Without it, the host reads the real `~/Documents` model
folder, and macOS asks for Documents access over and over: it can't keep an
Allow for a host launched this way. Don't rebuild into the folder of an app
that's still running, either; quit it first.
