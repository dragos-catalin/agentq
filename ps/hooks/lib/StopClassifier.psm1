<#
.SYNOPSIS
  Decide whether an assistant turn ending is a legitimate stop or a bail-out.

.DESCRIPTION
  Extracted from no-permission-stop.ps1 so it can be measured against real
  transcripts instead of six hand-picked examples.

  Measured before this rewrite: 483 turn endings in the local transcripts were
  followed by the user typing a bare "continua" / "Continue". The hook blocked
  113 of them -- 23.4%. Two root causes, both found by replaying the hook over
  those endings rather than by reading it:

  1. The "legitimate reason to stop" list short-circuited 63 of 287 sampled
     endings (22%) on a bare TOPIC MENTION. Working on the brivio security
     tracker means every report contains "secret", "credentials", "blocker" --
     so the exemption fired on almost every security turn. An exemption that
     matches the subject matter instead of the situation fails open.

  2. "Needs your decision" / "asteapta aprobarea ta" were treated as REASONS TO
     STOP. They are the opposite: a real decision is exactly what askQuestions
     exists for, and that tool returns its answers inside the same turn. Ending
     the turn to ask in prose is the failure, not the remedy.

  The classifier therefore has exactly ONE broad exemption -- the turn actually
  called askQuestions -- plus a short list of situations where continuing is
  impossible or forbidden by another rule.
#>

Set-StrictMode -Version Latest

# ---------------------------------------------------------------------------
# Genuine reasons a turn may end with work outstanding.
#
# Each must describe the SITUATION, not the topic. "secret" is a topic;
# "I do not have the credentials" is a situation. Every pattern here is a
# full clause for that reason.
# ---------------------------------------------------------------------------
$script:Legitimate = @(
    # Something outside the machine is required. The agent cannot proceed alone.
    '(?i)\b(you|the user) (must|need to|have to) run\b',
    '(?i)\brequires? (manual|human|physical) (intervention|action|approval|access)\b',
    '(?i)\btrebuie s[ăa] (rulezi|execu[țt]i|faci) tu\b',
    '(?i)\bnu (am|dispun de) (acces|credentiale|creden[țt]iale|permisiuni|drepturi)\b',
    '(?i)\bI (do not|don''t) have (the )?(credentials|access|permission|the key)\b',
    '(?i)\bnecesit[ăa] acces (fizic|manual|la consol[ăa])\b',

    # Another agent's history rewrite broke the tree. multi-agent-coordination
    # says STOP AND REPORT, never attempt unilateral history surgery.
    '(?i)\b(rebase|history rewrite|force-push) (by another agent|broke)\b',

    # The next step needs the user's EYES on something the agent cannot
    # observe: a physical device, their browser session, a hardware button, a
    # visual judgement. Verified against real endings -- "try the Rotate
    # button now and tell me if it behaves" and "tell me what you see in
    # chrome://settings/..." are correct stops, not bail-outs. Deliberately
    # narrow: it requires an explicit request to look/try, not just a mention.
    '(?i)\b(try|click|press|open|check|look at) (the )?[^.\n]{0,40}\b(and (tell|let) me|then (tell|let) me)\b',
    '(?i)\b(zi|spune)-mi ce (vezi|apare|se [îi]nt[âa]mpl[ăa])\b',
    '(?i)\b(încearc[ăa]|incearc[ăa]|apas[ăa]|deschide) [^.\n]{0,40}\b[șşs]i (zi|spune)-mi\b',
    '(?i)\bconfirm[ăa]? vizual\b|\bnu pot vedea (ecranul|browserul|dispozitivul)\b',
    '(?i)\bI cannot (see|observe) (your|the) (screen|browser|device)\b'
)

# ---------------------------------------------------------------------------
# Ending the turn to wait for a background job.
#
# terminal-session-hygiene (rewritten 2026-10-12): a background job is NOT a
# pause. The agent keeps working on every independent item while it runs, and
# ending the turn on a job is legitimate ONLY when (1) no open todo remains
# except ones that depend on the job, (2) the closing message lists no other
# work it will do afterwards, and (3) it names the job concretely. Measured
# over 30 days: 377 of 7347 turns ended just to wait; in 21% the message
# listed work it could have done; 31 stalled until the user typed "continue"
# (median 89 min).
# ---------------------------------------------------------------------------
$script:WaitStops = @(
    '(?i)\b(job|build|deploy|training run|test suite|run|e2e) is (still )?running\b.{0,80}\b(notif|when it (completes|finishes)|report back|pick (this |it )?up)\b',
    '(?i)\bruleaz[ăa] [îi]n fundal\b.{0,80}\b(notific|revin|c[âa]nd (se termin[ăa]|termin[ăa]))\b',
    '(?i)\bwaiting for the (background|async) (job|command|task) to (complete|finish)\b',
    # Real phrasings from missed endings (2026-09-25 sample): the agent names
    # the notification it is waiting on. Requires "notification" or an
    # explicit "when <it/the X> finishes/lands/arrives" -- not a bare "later".
    '(?i)\b(wait(ing)? for|act on|on) the (completion|deploy|build) notification\b',
    '(?i)\bwhen the (completion |deploy |build )?notification (arrives?|comes|lands?)\b',
    '(?i)\bwhen the (deploy|build|run|job|upload|training)s? (notification )?(finish(es)?|lands?|arrives?|completes?)\b',
    '(?i)\b(still (running|building|deploying)|running) in the background\b.{0,120}\b(pick (this|it) up|when (they|it) finish)',
    '(?i)\b(pick (this |it )?up|resume|continue) when (it|they|the \w+) (completes?|finish(es)?|lands?|is done)\b',
    '(?i)\bending the turn (here )?(to wait|and (will )?act on)\b',
    '(?i)\bqueued behind\b.{0,80}\b-Wait\b',
    '(?i)\ba[șşs]tept notificarea\b|\bc[âa]nd vine notificarea\b',
    '(?i)\ba[șşs]tept (deploy|build|job|rularea|finalizarea|terminarea|testele|e2e)',
    # 2026-10-15: 10 of 12 real misses were 'I''ll be notified / resume / continue / pick up when|once ...'
    '(?i)\bI(''ll| will) (be notified|resume|continue|pick (this |it )?up|act on|report back|come back)\b.{0,80}\b(when|once|as soon as|the moment)\b',
    '(?i)\b(end|ending) the turn\b.{0,60}\b(wait|resume|notif|until)',
    '(?i)\bthe (completion )?notification will (arrive|come|resume)\b',
    '(?i)\bwaiting on (the |two |both |\d+ )?(background )?(gate|jobs?|builds?|deploy|release|run|probe)s?\b',
    '(?i)\ba[șşs]tept (ca|s[ăa])\b.{0,80}\b(release|deploy|build|job|gate|e2e|staging|prod)'
    # Measured 2026-11-24 over the local session store (1610 sessions): of the
    # 50 recent "continua" nudges in the Nov 17+ window, the closing message was
    # a PROMISE TO COME BACK rather than a named wait -- "Revin automat cand se
    # incheie jobul, ca sa confirm verdictul", "stau la wait#1", "revin cu
    # rezultatul". The agent names the job, so JobHandle matched and the ending
    # was classified 'legit-wait' and allowed -- while the user still had to
    # type "Continua". Naming what you wait for is not the same as having
    # waited: the correct ending does ONE bounded wait-job.ps1 first.
    '(?i)\brevin (automat )?(c[âa]nd|dup[ăa] ce|[îi]ndat[ăa] ce|imediat ce|cand)\b',
    '(?i)\brevin cu (rezultatul|verdictul|raportul|concluzia|restul|r[ăa]spunsul)\b',
    '(?i)\bte (anun[țt]|informez|anunt) (c[âa]nd|[îi]ndat[ăa] ce|imediat ce|cand)\b',
    '(?i)\b(stau|r[ăa]m[âa]n) la wait\b',
    '(?i)\bI(''ll| will) (report|come) back\b',
    # 2026-11-29: real endings named the land/poll and the notification they
    # were waiting for without any of the shapes above.
    '(?i)\bwait(ing)? for the (land|merge|poll|slot|ticket|release|pre-?flight)\b',
    '(?i)\b(will )?notify me\b.{0,60}\b(when|as|once)\b',
    '(?i)\bas they land\b',
    # 2026-11-29: "Astept PASS, apoi commit pe cai explicite + agentq land" and
    # "Astept o runda finala lunga, apoi consemnez" -- waiting on a GATE verdict
    # or a queue round (not a job handle) with the plan after it. Plain ASCII
    # again: the fold covers "Aștept".
    '(?i)\bastept\b[^\n]{0,25}\b(PASS|verde|verdict|gate|CI|coada|rularea|finalizarea|terminarea|slot|runda|round|finala|marginit|bounded)\b',
    # ...and the same promise with the noun that was missing from the list:
    # "revin cu confirmarea când termina".
    '(?i)\brevin cu (rezultatul|verdictul|raportul|concluzia|restul|r[ăa]spunsul|confirmarea|confirmare)\b'
)

# The closing message promises more work after the job: that work is
# independent of the wait (or should be started now), so the stop is a stall.
$script:WaitPendingWork = @(
    '(?i)\bthen I(''ll| will)\b',
    '(?i)\bthen (verify|deploy|run|commit|land|check|continue|update|fix)\b',
    '(?i)\bafter (it|that|this|the \w+) (lands?|finish(es)?|completes?|is done|passes)\b',
    '(?i)\bremaining( steps| categories| work| items)?\b',
    '(?i)\bnext( step)?s?\s*:',
    '→',
    '(?i)\bdup[ăa] ce\b',
    '(?i)\bapoi\b',
    '(?i)\bpa[șşs]ii r[ăa]ma[șşs]i\b|\bce mai urmeaz[ăa]\b|\bstill to do\b'
)

# A concrete handle on the job being waited for.
$script:JobHandle = '(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b|\bjob [\w.-]*\d[\w.-]*|\bPID \d+|\S+\.(log|out)\b|\brun[ -]id\b|\bterminal [`''"]?[0-9a-f]{8}\b|\b(ci|run|e2e|job|build)\s+#?\d{6,}\b'

# ---------------------------------------------------------------------------
# Asking permission in prose. The turn is handed back for a word the agent
# already had.
# ---------------------------------------------------------------------------
$script:Asks = @(
    # English
    'Want me to\b',
    'Would you like me to\b',
    'Shall I\b',
    'Should I (continue|proceed|start|go|now|also|first)\b',
    'Do you want me to\b',
    'Let me know (if|when|whether|which)\b',
    '\bsay the word\b',
    '\bJust say go\b',
    "tell me (and|to) I'?ll\b",
    '(Ready|Happy) to proceed\b',
    'Proceed\?|Continue\?',
    'Which (one|would you|do you|of these)\b',
    'How would you like\b',
    '\bif you want me to\b',
    "I can (also|then|now) .{0,40}\bif you\b",
    'awaiting (your )?(confirmation|input|decision|go-ahead|approval|sign-?off)',
    'ready when you are\b',
    'your (call|choice|decision)\b',
    'up to you\b',
    'you (need|have) to decide\b',
    'pending (your )?(approval|decision|confirmation)\b',
    'with your (approval|go-ahead|sign-?off)\b',
    # Measured 2026-11-24: the local store holds 19 turns where the user had to
    # write "intreaba-ma din nou acele intrebari si continua lucrul" -- the
    # agent had opened a question round and then ended the turn saying it was
    # waiting, e.g. "The question round is pending on your side ... I'll wait
    # for your answers before starting X". `pending (your )?(approval|...)`
    # did not match "pending on your side", so the ending passed.
    'pending on your side\b',
    '\bwait(ing)? for your (answers?|input|reply|response)\b',
    '(?i)\bpe partea (ta|dumneavoastr[ăa])\b',
    '(?i)\bA[șşs]tept (r[ăa]spunsul|s[ăa] [îi]mi r[ăa]spunzi|s[ăa]-mi r[ăa]spunzi)\b',

    # Romanian. The user writes Romanian, so replies are Romanian, and this is
    # where nearly all of the misses were.
    'Vrei s[ăa] (continui|continu[ăa]m|fac|facem|trec|trecem|adaug|repar|[îi]ncep)\b',
    'Dore[șşs]ti s[ăa]\b',
    'S[ăa] continui\b|S[ăa] trec la\b|S[ăa] fac\b|S[ăa] aplic\b|S[ăa] [îi]ncep\b',
    'Continui cu\b',
    'Pot s[ăa] (continui|trec|fac)\b',
    'A[șşs]tept (confirmarea|r[ăa]spunsul|decizia|aprobarea|s[ăa]-mi spui)',
    'Spune-mi (dac[ăa]|c[âa]nd|ce|care)\b',
    '[ÎI]mi spui (dac[ăa]|c[âa]nd|[șşs]i)\b',
    'Care (variant[ăa]|op[țt]iune|dintre)\b',
    'Confirmi\?|Continu[ăa]m\?|Merg mai departe\?|E ok\?',
    'c[âa]nd (decizi|[îi]mi spui|vrei tu)\b',
    'r[ăa]m[âa]ne la tine\b|decizi tu\b|e decizia ta\b|decizia ta\b|alegerea ta\b',
    'a[șşs]teapt[ăa] (aprobarea|decizia|confirmarea) ta\b',
    'au nevoie de aprobarea ta\b|cu aprobarea ta\b|cer(e|i)? aprobare\b',
    'dac[ăa] (vrei|e[șşs]ti de acord|aprobi)\b'
)

# ---------------------------------------------------------------------------
# Soft stops. No question is asked, yet the closing message names work that is
# still outstanding, or recommends it instead of doing it.
# ---------------------------------------------------------------------------
$script:SoftStops = @(
    # Real AXIOM stop: dispatch was announced but no subagent tool was called.
    '(?im)(?:^|[.!?]\s+)(?:Now\s+)?(?:I\s+(?:will\s+)?(?:dispatch|launch|spawn)|(?:I am|I''m)\s+(?:dispatching|launching|spawning)|dispatching|launching|spawning)\b[^\n]{0,100}\b(?:wave|writers?|workers?|sub[- ]?agents?|agents?)\b[^\n]{0,200}[.!]?\s*\z',

    # Actual 2026-11-14 endings: action announcements in present progressive.
    '(?im)(?:^|[.!?]\s+)(?:I am|I''m)\s+(?:writing|implementing|fixing|building|testing|applying|inserting|updating|verifying)\b[^\n]{1,240}\s*\z',
    '(?im)(?:^|[.!?]\s+)(?:writing|implementing|fixing|building|testing|applying|inserting|updating|verifying)\b[^\n]{0,180}\bnow\b[^\n]{0,60}\s*\z',
    # Actual 2026-11-13 failures: the final response announced an action,
    # but made no tool call. Completed reports ("Am reparat") do not match.
    '(?im)(?:^|[.!?]\s+)(?:Acum\s+)?(?:(?:Le|O|[ÎIîi]l)\s+)?(?:inserez|repar|corectez|adaug|modific|implementez|scriu|rulez|testez|verific|continui|aplic|rezolv|actualizez|finalizez)\b(?:[^\n.!?]|\.(?=[A-Za-z0-9])){1,220}[.!]?\s*\z',
    # Outstanding-work headings, markup-agnostic. Chasing "## Ce urmează" then
    # "**Urmează**" then "Urmează:" lost three times in a row; match the
    # STRUCTURE -- a short standalone line that is only a next-work cue.
    '(?im)^[\s#*_>\-\u2014\u2013]*(ce urmeaz[ăa]|urmeaz[ăa]|ce mai urmeaz[ăa]|mai departe|[îi]n continuare|pa[șşs]ii urm[ăa]tori|urm[ăa]torii pa[șşs]i|ce r[ăa]m[âa]ne|r[ăa]m[âa]ne|r[ăa]m[âa]n|ce recomand|recomand[ăa]ri|next|what(''s| comes| is)? next|next (up|steps?)|coming up|remaining|what remains|still to do|to ?do|open items|follow-?ups?)[\s#*_:.\u2014\u2013]*$',

    # Same cue but as the head of a sentence, which the anchored form misses.
    # Allow qualifying words before the colon: the observed miss was
    # "Ce urmeaza, in ordinea valorii:" -- the comma defeated an anchored form.
    '(?im)^\s*[#*_>\-]*\s*(ce urmeaz[ăa]|ce r[ăa]m[âa]ne|ce mai r[ăa]m[âa]ne|mai departe|[îi]n continuare|apoi urmeaz[ăa]|ce recomand|recomand [îi]n continuare|r[ăa]m[âa]ne(,| tot)? cu aprobare|urm[ăa]torul pas|urm[ăa]torii pa[șşs]i|next steps?|what''s next)\b[^\n:]{0,60}[:\u2014]',

    # A markdown HEADING whose text is a next-work cue, with anything after it.
    # "## Ramane, tot cu aprobare" defeated both forms above: the comma broke
    # the end-anchored one, and there is no colon for the other.
    '(?im)^\s*(#{1,6}|\*\*)\s*(ce urmeaz[ăa]|urmeaz[ăa]|ce r[ăa]m[âa]ne|r[ăa]m[âa]n[e]?|mai departe|[îi]n continuare|pa[șşs]ii urm[ăa]tori|ce recomand|recomand[ăa]ri|next|next steps?|remaining|what remains|to ?do|open items|follow-?ups?)\b',

    # A RECOMMENDATIONS heading. The Romanian "Recomandari" was covered while
    # the English "## Recommendations" was not -- the exact shape the user
    # screenshotted. A recommendation the agent can execute itself is deferred
    # work wearing a disguise: naming three tasks it was able to do is the
    # failure, whatever the heading calls them.
    '(?im)^\s*(#{1,6}|\*\*)\s*(recommend(ation)?s?|suggest(ion)?s?|recomand[ăa]ri|sugestii)\b',
    '(?im)^\s*(#{1,6}|\*\*)\s*(what|things) (i''?d |I would |you could |to )?(recommend|suggest|consider)\b',

    # The cue mid-sentence, in bold, introducing the next task -- observed as
    # "...nu mai e evident stricat. **Urmatorul pas:** portarea celor sase".
    '(?i)\*\*\s*(urm[ăa]torul pas|urm[ăa]torii pa[șşs]i|ce urmeaz[ăa]|mai departe|next step|next steps)\s*:?\s*\*\*',
    '(?i)\b(urm[ăa]torul pas|next step)\s*:',

    # English "Next:" introducing the next task mid-line -- the top miss on the
    # 60 newest transcripts (2026-09-25): "Tracker: 24 done ... Next: **EP-013**".
    '(?i)(^|[.;)]\s+)\**\s*(next|up next)\s*\**\s*:\s*\**\S',
    # Romanian short form: "... + session note. Următorul: **R4** - ..."
    '(?i)(^|[.;)]\s+)\**\s*urm[ăa]to(rul|area)\s*\**\s*:\s*\**\S',

    # The turn ENDS by announcing work instead of doing it: "Now I have enough.
    # Let me implement, starting with O." Anchored to the very end of the text so
    # a mid-report "let me explain" does not match.
    '(?i)\b(let me|now i''?ll|i''?ll now|i will now) (implement|start|begin|write|build|fix|continue|proceed|apply)\b[^\n]{0,160}\s*\z',

    # "Recomand 1 ca urmatorul", "Recomand sa incepi cu X" -- nominating the
    # next task by number or name and stopping.
    '(?i)\brecomand\b[^.\n]{0,40}\b(ca (urm[ăa]torul|urm[ăa]toarea|prim(ul|a)))\b',
    '(?i)\brecomand s[ăa] (începi|[îi]ncepi|continui|faci|treci)\b',

    # A closing enumerated backlog. Two or more numbered items in the tail,
    # each naming a thing to do, with no claim that any of them is done. This
    # is the single most common missed shape in the Romanian transcripts: a
    # tidy report whose last third is a ranked list of future work.
    '(?sm)^\s*1\.\s+\*\*[^\n]{3,120}\*\*[^\n]{0,300}\n(?:[^\n]*\n){0,6}?\s*2\.\s+\*\*',
    '(?im)^\s*R[ăa]m[âa]n[e]?\b',
    'R[ăa]m[âa]n\s*\(',

    # Work parked for later.
    '(?im)\b(de (completat|implementat|ad[ăa]ugat|f[ăa]cut|scris|migrat|conectat|finalizat|verificat))\b(?![^.\n]{0,20}\b(deja|a fost|au fost|este|sunt)\b)',
    '(?i)\bl[ăa]sat ca (implementare|task|lucru|de f[ăa]cut)\b|\br[ăa]mas de\b|\burmeaz[ăa] s[ăa] (fie|se|adaug|fac|implementez)\b',
    '(?i)\bleft (as|for) (an? )?(implementation|follow-?up|exercise|later|todo)\b|\bstubbed (out )?for now\b|\bplaceholder for\b',
    '(?i)\bnot (yet )?(done|implemented|wired|deployed)\b',
    '(?i)\bam[âa]n(at|[ăa]m)\b|\bdeferred\b|\bleft for later\b|\bout of scope for now\b',
    '(?i)\bdeliberately did not\b|\bnu am (atins|f[ăa]cut|reparat|apucat)\b',

    # "Then you/we do X" -- assigning the next step to a future turn.
    '(?im)\bapoi (generaliz|faci|facem|trec|trecem|urmeaz|adaug|scriem|continu|raportez|deleg|lans|pornesc|rulez|verific)\w*\b',
    '(?im)\b(then|next) (we|you)(''ll| will| can)?\s+(do|write|add|generalise|generalize|create|build|handle)\b',

    # Recommending instead of doing. This was the single most common missed
    # shape in the Romanian transcripts: a tidy report whose last paragraph
    # nominates the next task and stops.
    "(?i)(one thing )?I'?d recommend( next)?\b",
    '(?i)\bnext steps? would be\b|\ba next step\b|\bthe next step is\b',
    '(?i)\bcel mai (valoros|bun|important|util) pas (urm[ăa]tor|e|este)\b',
    '(?i)\bpasul urm[ăa]tor (e|este|ar fi)\b|\bprimul pas (e|este|ar fi)\b',
    '(?i)\ba[șşs] (începe|[îi]ncepe|face|merge|prefera) cu\b',
    '(?i)\b[îi]nainte de ele a[șşs]\b',
    '(?i)\brecomand(area mea)?( urm[ăa]toare)?\s*[:e]\b|\bce recomand\b',
    '(?i)\bar (trebui|merita) (s[ăa] )?(urmeze|fie urmat|f[ăa]cut|ad[ăa]ugat)\b',
    '(?i)\((not done|nu (e|este) f[ăa]cut|nef[ăa]cut|pending|undone|neterminat)\)',

    # Announced but unshipped.
    '(?i)doar [îi]n commit-uri(le)? locale|not (yet )?deployed|nedeploy',
    '(?i)\bnothing (is )?committed\b|\bnu am comis nimic\b|\bnimic nu e commit',
    '(?i)\bhas not run\b|\bnu a rulat\b|\bnu am rulat\b',
    '(?i)\b(applied|aplicat[ăa]?) (only )?locally only\b|\bdoar local\b.{0,40}\b(staging|produc)',

    # A backlog list introduced by an outstanding-work cue.
    '(?si)(r[ăa]m[âa]n|urmeaz[ăa]|todo|backlog|de f[ăa]cut|next|open)\b.{0,60}\b[A-H]\.\s+\S',
    '(?i)urmeaz[ăa]( s[ăa])?:|To do:|TODO:|Backlog:|Open items:',
    # 2026-11-29 (symmetry): the shapes measured missing today live in
    # StillWorking; SoftStops knows the OLDER spellings of the same intent, so any
    # branch that consults one list but not the other can still leak. Duplicated
    # deliberately -- a second match costs nothing, a missed one costs a turn.
    '(?im)^\s*[\*\-#>\s]*[^\n]{0,40}?\b(ramas|ramase)\b[^\n]{0,50}[:\u2014\u2013]',
    '(?im)^\s*[\*\-#>\s]*trackere?\b[^\n]{0,60}\b(todo|in progress|in-progress|deschis|deschise|blocat)\b',
    '(?i)\bdup[ăa] (ce )?(PASS|verde|CI|gate|teste|verificare|aprobare)\b[^\n]{0,60}[,:]',
    '(?i)\bthe remaining\b[^\n]{0,80}:\s*$',
    '(?im)^[\s#*_>\-\u2014\u2013]*[^\n]{0,30}?\b(ce r[ăa]m[âa]ne|ce mai r[ăa]m[âa]ne|r[ăa]m[âa]ne|r[ăa]m[âa]n)\b[^\n]{0,40}\b(deschis|deschise|de facut|de reparat|de validat|de trimis|nerezolvat|pentru)\b'
)

# A handoff mention: pointing at a handoff note, or suggesting a new chat.
$script:HandoffMention = '(?i)\bhand-?off (note|is (in|at|written|saved)|file|written|updated|saved|prompt)\b|\b(wrote|updated|saved|scris|actualizat) (the |a |un )?hand-?off|\bhandoff-ul\b|\b(fresh|new|separate|next) (chat|conversation)|\bnew (agent )?session to (continue|resume|pick)\b|\b(chat|conversa[țt]ie|sesiune) nou[ăa]?\b|\bnoua (conversa[țt]ie|sesiune)\b'
# The prompt itself: a fenced text block anywhere in the message.
$script:HandoffPrompt = '(?m)^\s*```\s*text\s*$'
# The closing contract's explicit "nothing is open, no next prompt" (ASCII-folded text).
$script:NoPromptNeeded = '(?i)\b(?:niciun|nici un|fara)\s+(?:alt\s+)?prompt\b|\bno\s+(?:further\s+|next\s+|follow-?up\s+)?prompt\s+(?:is\s+)?(?:needed|required|necessary)\b|\bnu\s+(?:mai\s+)?(?:e|este)\s+nevoie\s+de\s+(?:un\s+|alt\s+)?prompt\b'
$script:LastStatusNote = ''

# ---------------------------------------------------------------------------
# Work that is STILL OUTSTANDING, matched against the PROSE of the ending
# with fenced code blocks removed (user 2026-11-29).
#
# Measured over the 14 h to 2026-11-29 08:00 (1261 turn endings across 79
# local transcripts): 79 endings were followed by the user typing "Continua" /
# "Try Again", and only 15 of them were blocked. In ALL 79 the closing message
# ended with a fenced next-chat prompt, which defeated BOTH mechanisms at once:
#   * the \z-anchored announcement patterns never saw the prose, because the
#     message no longer ended at the sentence -- it ended at the fence; and
#   * the handoff rule only checked whether a prompt was PRESENT, so the prompt
#     acted as camouflage: "Let me read both writers." shipped with a prompt and
#     passed while the agent still had work in hand.
# These patterns are therefore deliberately UNANCHORED, and run on the prose.
# ---------------------------------------------------------------------------
$script:StillWorking = @(
    # 2026-11-29, the user's own case. An ending that names the next action in
    # the SIMPLE present, or names "the remaining" batch, escaped: the -ing
    # patterns wanted an -ing word right before a colon, the "remaining" ones
    # wanted a markdown heading, and "While the diagnosis runs, I dispatch the
    # remaining three writers." is neither (38 such endings in the 16 h before
    # this fix ended a turn while naming the work).
    '(?im)(?:^|[.!?]\s+)(?:Now\s+)?(?:let me|I(''ll| will)|I am|I''m|I)\s+(?:use|gather|dispatch|launch|spawn|finish|complete|tackle|port|proceed|handle|move on|do|write|land|migrate|pick|take|start|begin)[^\n]{0,60}\b(remaining|r[ăa]mase|r[ăa]mas|ce mai r[ăa]m[âa]ne|restul|next|urm[ăa]tor)\b',
    '(?i)\bthe remaining\b[^\n]{0,80}:\s*$',
    '(?i)\b(dispatch|launch|spawn|write|land|fix|verify|migrate|tackle|handle|finish|file|work on|move on to|gather|run)\w*\b[^\n]{0,50}\bthe remaining\b',
    # Romanian "ramas"/"ramase" is a DIFFERENT word from "ramane", and nothing
    # in the list covered it: "**Ramas dupa auth verde:**" and "Un singur ripple
    # ramas, cu motivul lui:" both ended a turn. Written in PLAIN ASCII on
    # purpose: ConvertTo-AsciiFold has already removed the diacritics, so one
    # pattern covers "ramas" and "rămas" alike.
    '(?im)^\s*[\*\-#>\s]*[^\n]{0,40}?\b(ramas|ramase)\b[^\n]{0,50}[:\u2014\u2013]',
    # 2026-12-05: negation guard. "Nu a ramas niciun element deschis" / "nimic nu a ramas
    # deschis" MEAN nothing is outstanding, but the bare phrase matched and BLOCKED a correct
    # closure (a real false positive: it blocked the agent that had just fixed the hook). .NET
    # regex supports variable-length lookbehind, so the negation is asserted directly.
    '(?i)(?<!\bnu )(?<!\bnu a )(?<!\bnu au )(?<!\bnimic )(?<!\bniciun )(?<!\bnicio )\b(ramas|ramase)\b[^\n]{0,25}\b(deschis|deschise|de facut|de reparat|de validat|de trimis|pentru)\b',
    # "**Tracker-e deschise, ca fapt:**" / "Trackere: ... `todo` datate": the
    # tracker law (request-intake.md) makes a closing message NAME the open rows,
    # and a name that opens the next chat instead of the work is the leak.
    '(?im)^\s*[\*\-#>\s]*trackere?\b[^\n]{0,60}\b(todo|in progress|in-progress|deschis|deschise|blocat)\b',
    '(?im)^\s*[\*\-#>\s]*(deschis|deschise)\b[^\n]{0,20}[,:]',
    # "Dupa PASS: commit pe cai explicite, agentq land, verificare..." -- the plan
    # after a gate result, with no verb of doing anywhere in the ending.
    '(?i)\bdup[ăa] (ce )?(PASS|verde|CI|gate|teste|verificare|aprobare)\b[^\n]{0,60}[,:]',
    # An outstanding-work heading that has TEXT after the cue: "## Ce ramane
    # deschis", "Ce mai ramane de facut", "**Tracker-e ramase deschise, ca
    # fapt:**". The heading patterns above need the cue to end the line (or to be
    # bolded), which is exactly why the screenshot's heading passed.
    '(?im)^[\s#*_>\-\u2014\u2013]*[^\n]{0,30}?\b(ce r[ăa]m[âa]ne|ce mai r[ăa]m[âa]ne|r[ăa]m[âa]ne|r[ăa]m[âa]n)\b[^\n]{0,40}\b(deschis|deschise|de f[ăa]cut|de reparat|de validat|de trimis|nerezolvat|pentru)\b',

    # 2026-11-29: the same progressive announcement WITHOUT a trailing colon but
    # naming the next step: "Checking how `TARGET_DB=prod` resolves before
    # running it." -- verb, object and next step, and it ended a turn.
    '(?im)\b(checking|reading|verifying|implementing|fixing|tracing|inspecting|measuring|comparing|validating|gathering|finding|collecting|porting|wiring|scoping|reviewing)\b[^\n]{0,120}\bbefore (running|doing|applying|committing|pushing|landing|dispatching|re-?running|writing|starting|testing)\b[^\n]{0,30}\.\s*$',

    # An announcement of the very next action, in first person.
    '(?im)(?:^|[.!?,;:]\s+)(?:Now\s+)?(?:let me|I(''ll| will)|I am|I''m)\s+(?:read|check|look|start|begin|write|implement|fix|apply|update|verify|test|build|run|compile|dispatch|launch|spawn|continue|proceed|correct|adopt|open|cite|inspect|trace|measure|compare|extract|list|validate|re-?read|re-?check|diagnose|find|grep|search|locate|collect|gather|port|refactor|patch|move|rename|wire|scope|review|browse|walk|figure|swap|bump|pin|trim|tighten|harden)\b',
    '(?im)(?:^|[.!?,;:\-\u2013\u2014]\s+)(?:Acum\s+)?(?:citesc|verific|adaug|modific|implementez|scriu|rulez|testez|aplic|repar|corectez|continui|adopt|deschid|urmaresc|m[ăa]sor|compar|validez|extrag|listez|reiau|reverific|recitesc|scanez|deleg|dispatch|lansez|lanshez|pornesc|preg[ăa]tesc|[îi]ncerc|raportez|investighez|analizez|diagnostichez|reproduc|izolez|opresc|urc|ridic|inchid|repornesc|relansez|refac|port|migrez|curat)\b',
    # Week report 2026-11-29 (7 days): three shapes survived every list above.
    # (a) the impersonal reflexive announcement at the very END of the message --
    # "...Acum se landeaza."; (b) the promise that the RESULTS will come back to
    # the agent -- "Their results will resume me."; (c) a tracker pointer as the
    # last line -- "Urmarirea de proiect este in plan/...csv".
    '(?im)\b(?:acum\s+)?se (landeaz|public|repar|testeaz|verific|aplic|scri|adaug|activeaz|rul|proceseaz)\w*\b[^\n]{0,40}\.\s*$',
    '(?i)\b(results|they|it|the jobs?) will (resume|wake|come back to|get back to) me\b',
    '(?i)\b(urm[ăa]rirea|tracker-ul|trackerul) (de proiect )?(este|e) [îi]n\b',
    # Present-progressive reporting of the next action, with a trailing colon.
    # The words too/now are common but not required: measured 2026-11-29, real
    # endings were "Adopting V1 in my file and correcting the help text:".
    '(?im)\b(?:writing|reading|checking|verifying|implementing|fixing|applying|updating|adopting|dispatching|correcting|tracing|inspecting|measuring|comparing|extracting|listing|validating|publishing|re-?publishing|re-?running|re-?wiring|drafting|outlining|briefing|delegating)\b[^\n]{0,160}(?:\b(?:too|now)\b[^\n]{0,40})?:\s*$',
    # Romanian first-person next-action line ending in a colon.
    '(?im)(?:^|[.!?]\s+)(?:Adopt|Aplic|Corectez|Adaug|Modific|Scriu|Rulez|Testez|Verific|M[ăa]sor|Compar|Extrag|Listez|Validez|Reiau|Continui|Deschid|Citesc|Actualizez|Repar|Scanez|Deleg|Lansez|Pornesc|Preg[ăa]tesc|Ra[pt]ortez)\w*\b[^\n]{0,160}:\s*$',
    # A bare "Next:" / "Urmatorul:" introducing the outstanding item.
    '(?i)(?:^|[.;)]\s+)\**\s*(?:next|up next|urm[ăa]to(?:rul|are))\s*\**\s*:\s*\**\S',
    # Residual work handed to "the rest" or to a later chat: the phrasing that
    # looks like a tidy closure while it actually parks work (measured
    # 2026-11-29: "Pentru restul, deschide un chat nou." and "Updated the
    # handoff note; continue in a new chat." both passed and both stalled).
    '(?i)\bpentru restul\b',
    '(?i)\brestul\b[^\n]{0,40}\b(chat|nou|urm[ăa]tor|de f[ăa]cut|r[ăa]mas)\b',
    '(?i)\bthe rest\b[^\n]{0,40}\b(chat|new|next|remains?|left)\b',
    # 2026-12-05: the continuous-research "loop" endings (user screenshot, 4 examples from
    # the frontiers research loop). Each closed by NAMING the next problem -- "next target
    # three-sum-conjecture", "Next problem in the loop: I'm extending ...", "the next row
    # should be ..." -- and/or by stating the loop keeps going: "the loop continues from
    # here", "the loop is resumable". All four classified Block=False, so the user had to
    # type "Continua". Naming the next piece of work IS the bail-out this family exists to
    # catch, whatever the agent calls it, so the loop vocabulary belongs here.
    '(?i)\bthe loop (continues|goes on|keeps going|stays (armed|open)|remains (armed|open)|is (still )?(armed|resumable|open|going|in progress))\b',
    '(?i)\b(continuing|resuming|returning to|back to|back in) the loop\b',
    '(?i)\bnext (target|problem|row|item|case|entry|task)\b',
    '(?i)\b(bucla|loop-?ul) (continua|ramane (deschisa|armata)|e (armata|deschisa))\b',
    # 2026-12-05 (idea a, owner-ticked): broader loop / next-work nomination phrasings, so the
    # class is covered and not just the four screenshot spellings. The 'remaining' one carries a
    # negative lookahead for completion words, so "the remaining items are done" stays allowed.
    '(?i)\b(i''?ll|i will|i''?m|i am) (take|pick|pick up|tackle|attack|extend|push|re-?derive|corroborate|record|regenerate|probe|widen|deepen|anchor) (up )?(the )?(next|another|remaining)\b',
    '(?i)\b(continuing|proceeding|moving on|carrying on) (with|to) the (next|remaining)\b',
    '(?i)\b(onto|on to|onwards to) the next (target|problem|row|item|task|case)\b',
    '(?i)\b(picking|taking|tackling|attacking) (up )?(the )?(next|another|remaining)\b',
    '(?i)\bthe remaining (rows?|ones?|items?|problems?|cases?)\b(?!\s*(are|is|were|was|have|has|all|now|done|closed|verified)\b)',
    '(?i)\b(urmatorul|urmatoarea) (target|obiectiv|item|rand|problema)\b'
    # NOTE (2026-11-30): the two "continue ... new chat" patterns used to live HERE, in
    # the outstanding-work family. They belong to the CUE family ($NewChatCue) instead:
    # while they sat here, no exemption could reach them, so "You can continue with
    # anything new in a fresh chat" -- the phrasing the user endorsed -- was blocked as
    # residual work. Moving them keeps one owner per rule, and the new-scope framing now
    # applies to the decision that actually depends on it.
)

# A CLOSURE: the agent judged the goal complete and says anything further
# belongs in a new chat. When nothing is still outstanding this is a CORRECT
# ending and the next-chat prompt is OPTIONAL -- the user does not want the
# prompt block pushed when the agent itself recommends that nothing more should
# be started for the goal (2026-11-29).
$script:ClosureJudgement = '(?i)\b(?:nimic (?:altceva|de f[ăa]cut)|nu mai (?:e|este|r[ăa]m[âa]ne) (?:nimic|de)|gata pe (?:asta|acest)|totul (?:e|este) (?:gata|f[ăa]cut|terminat)|goal (?:is )?(?:done|complete)|everything (?:is )?done|nothing (?:else|more|left)|all done|nimic [îi]n lucru|obiectivul\b[^\n]{0,25}\b(?:e|este)\b[^\n]{0,15}\b(?:[îi]ncheiat|incheiat|complet|gata)|scopul\b[^\n]{0,25}\b(?:e|este)\b[^\n]{0,15}\b(?:[îi]ncheiat|incheiat|atins)|no project tracker or task(?: of mine)? is open|nothing remains)\b'

# The NEW-CHAT CUE, on its own (user 2026-11-30: "sessions say to continue in a new
# chat but do not give me the prompt"). The discriminator is NOT mentioning a new
# chat -- it is telling the user to CONTINUE THE SAME WORK there:
#   BLOCK: "You can continue in a new chat."            (continuation, no prompt)
#   ALLOW: "Anything new can begin in a fresh chat."    (the closure he asked for)
# The four shapes below all require a continuation verb or a "the rest" framing, and
# $NewScopeFraming excludes the endorsed "anything new / orice subiect nou" phrasing.
$script:NewChatCue = @(
    '(?i)\b(continua|continui|continue|resume|reia|relua|relu[ăa]m|pick (this |it )?up|treci|move|du-te)\b[^\n]{0,60}\b(new|fresh|separate|next|alt[ăa]?|nou|nou[ăa])\b[^\n]{0,25}\b(chat|conversation|session|sesiune|conversa[țt]ie)\b',
    # Romanian puts the adjective AFTER the noun: "Continua in chat nou cu felia a doua."
    '(?i)\b(continua|continui|continue|resume|reia|relua|relu[ăa]m|pick (this |it )?up|treci|move)\b[^\n]{0,60}\b(chat|conversa[țt]ie|sesiune|conversation|session)\b[^\n]{0,15}\b(nou|nou[ăa]|new|fresh|alt[ăa]?|separate)\b',
    '(?i)\b(new|fresh|nou|nou[ăa])\b[^\n]{0,25}\b(chat|conversation|session|sesiune|conversa[țt]ie)\b[^\n]{0,60}\b(continua|continue|continui|resume|reia|restul|r[ăa]m[âa]ne|ramane|remaining|pick (this |it )?up)\b',
    '(?i)\b(chat|conversa[țt]ie|sesiune)\b[^\n]{0,15}\b(nou|nou[ăa])\b[^\n]{0,60}\b(continua|continue|continui|resume|reia|restul|r[ăa]m[âa]ne|ramane|remaining)\b',
    '(?i)\bpentru (ele|restul|asta|astea|acestea)\b[^.\n]{0,40}\bchat nou\b',
    '(?i)\b(restul|ce a r[ăa]mas|remaining|the rest)\b[^.\n]{0,40}\b(chat|conversa[țt]ie|sesiune)\b[^.\n]{0,15}\b(nou|new|fresh|alt)\b'
)

# Anything framed as NEW scope is the closure the user endorsed, never a handoff cue.
$script:NewScopeFraming = '(?i)\b(anything new|any new (work|thing|subject|scope)|orice (subiect|lucru|idee|sarcin[ăa]|munc[ăa]) nou|subiect nou)\b'

# 2026-12-01 (user): "chiar daca n-au acelasi scop, daca mai sunt trackere ramase in repo,
# sa imi ofere promptul corect". A prompt-carrying handoff stays an ESCAPE unless the message
# SAYS the remainder is a different subject. This is the one framing that makes such a handoff
# legitimate, and the block reason asks for it by name -- so the agent gets a cheap, explicit way
# to be right instead of an argument with the hook.
$script:OutOfScopeFraming = '(?i)\b(different (scope|subject|task|topic)|out of scope|separate (scope|subject)|another (subject|topic)|un alt (subiect|scop)|alt[ăa]? (tem[ăa]|sarcin[ăa]|problem[ăa])|subiect (diferit|nou)|scop (diferit|nou)|nu (are leg[ăa]tur[ăa]|tine|apartine) de (acest|acest chat|acest obiectiv)|independent de (acest|acest chat|acest obiectiv))\b'
# A bare sentence-initial done-word IS a closure claim (2026-12-02). Measured on the
# user's own ending: "Done. Other trackers remain open (codai-frontier-launch 161)."
# named open work and claimed completion, but ClosureJudgement has no bare "done", so
# the repo-tracker fact below was never consulted and the ending passed with no prompt.
# Matched against the de-emphasised tail ($tailNoEmph) so "**Done.**" counts too.
$script:DoneLexicon = '(?i)(?:^|[.!?\n]\s+)(?:done|gata|complete|completed|finished|termin[ăa]t[ăa]?|[iî]ncheiat[ăa]?|finalizat[ăa]?)\b'
# A prompt that exists only as a PATH. The user cannot paste a path, so this is the
# complaint in its purest form (measured: an ending that saved the ready-to-paste
# prompt verbatim into /memories/repo/handoffs/<x>.md and sent him to a new chat).
$script:PromptAsPath = '(?i)\b(prompt(ul)?|the prompt|textul gata de lipit)\b[^\n]{0,60}\b(e |este )?(in|at|salvat|saved|verbatim|scris|written)\b[^\n]{0,40}(/memories/|handoff|\.md\b)'

# ---------------------------------------------------------------------------
# The context is exhausted. User decision 2026-11-29: this IS a real stop -- the
# agent cannot keep working on a full context, and blocking it would loop until
# the runaway guard yields. But it is allowed ONLY when a handoff note exists,
# because the note is the entire recovery value of such an ending: measured
# 2026-11-29, the residual misses of that shape ended with "Urmarirea de proiect
# este in plan/..." and nothing else to resume from.
# ---------------------------------------------------------------------------
$script:ContextLimit = '(?i)\b(limita de context|limitei de context|contextul (e|este) plin|nu mai am context|fara context|context (is )?(full|exhausted|limit(ed)?)|out of context|context window (is )?(full|exhausted))\b'

# True when ANY pattern in the list matches. A direct `$text -match $array`
# does not behave as "any element" inside a module scope, so the check is
# explicit and deterministic.
function Test-AnyPattern {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [string[]]$Patterns)
    foreach ($p in $Patterns) { if ($Text -match $p) { return $true } }
    return $false
}

# Romanian diacritics folded to ASCII, ONE character for ONE character (so
# Substring offsets and lengths are unchanged). Measured 2026-11-29 on the
# ending the user screenshotted: it said "## Ce ramane deschis" -- unaccented --
# while the pattern that already knows this cue spells it "r[ăa]m[âa]ne". A cue
# the classifier HAS failed to fire over one missing diacritic, and agents mix
# both spellings inside a single session, so every pattern below is matched
# against the folded text and either spelling hits.
function ConvertTo-AsciiFold {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    if ($Text.Length -eq 0) { return $Text }
    $Text -creplace '[\u0103\u00e2]', 'a' -creplace '[\u0102\u00c2]', 'A' `
        -creplace '\u00ee', 'i' -creplace '\u00ce', 'I' `
        -creplace '[\u0219\u015f]', 's' -creplace '[\u0218\u015e]', 'S' `
        -creplace '[\u021b\u0163]', 't' -creplace '[\u021a\u0162]', 'T'
}

# ---------------------------------------------------------------------------
# 2026-12-01 (user, SECOND report): "chiar daca n-au acelasi scop, daca mai sunt
# trackere ramase in repo, sa imi ofere promptul corect". The prose patterns see
# only what the message NAMES; the repo's own tracker is the objective fact. The
# unified index is ~10.9 MB (measured: 1279 ms to parse in PS 5.1), so the read
# happens ONLY when the ending CLAIMS closure and named nothing itself -- never on
# an ordinary turn. Closed statuses are never counted; everything else is open.
# CODAI_TRACKER_INDEX overrides the path; it is read AT CALL TIME (a test sets it
# after Import-Module, and an import-time capture would silently ignore it -- the
# exact defect the first version of this helper shipped with).
# ---------------------------------------------------------------------------
$script:ClosedStatuses = @('done', 'dropped', 'cancelled', 'canceled', 'closed', 'duplicate', 'wontfix', 'invalid', 'obsolete')
$script:LastTrackerNote = ''

function Get-RepoOpenTrackerIds {
<#
.SYNOPSIS
  The open trackers of the repository rooted at $RepoRoot, from the unified index.
.OUTPUTS
  Objects { Id(string), Open(int), File(string) }, most-open first, at most MaxTrackers.
  Empty when the repo is not in the index or the index is unreadable (fail-open).
#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [int]$MaxTrackers = 6
    )
    if (-not $RepoRoot) { return @() }
    $indexPath = if ($env:CODAI_TRACKER_INDEX) { $env:CODAI_TRACKER_INDEX } else { Join-Path $HOME '.codai\coord\trackers\index.json' }
    if (-not $indexPath -or -not (Test-Path -LiteralPath $indexPath)) { return @() }
    $idx = $null
    try { $idx = [IO.File]::ReadAllText($indexPath) | ConvertFrom-Json } catch { return @() }
    if (-not $idx -or -not $idx.repos) { return @() }
    $leaf = Split-Path $RepoRoot -Leaf
    $full = ''
    try { $full = [IO.Path]::GetFullPath($RepoRoot).TrimEnd([char[]]'\/') } catch { $full = $RepoRoot }
    $repo = $null
    foreach ($r in @($idx.repos)) {
        if (-not $r) { continue }
        $rr = ''
        try { $rr = [IO.Path]::GetFullPath("$($r.root)").TrimEnd([char[]]'\/') } catch { $rr = "$($r.root)" }
        if (($full -and $rr -ieq $full) -or ("$($r.repo)" -ieq $leaf)) { $repo = $r; break }
    }
    if (-not $repo) { return @() }
    $open = @()
    foreach ($t in @($repo.trackers)) {
        if (-not $t) { continue }
        $n = 0
        if ($t.countsByStatus) {
            foreach ($p in $t.countsByStatus.PSObject.Properties) {
                if ($script:ClosedStatuses -notcontains ("$($p.Name)").ToLowerInvariant()) { $n += [int]$p.Value }
            }
        }
        if ($n -gt 0) { $open += [pscustomobject]@{ Id = "$($t.id)"; Open = $n; File = "$($t.file)" } }
    }
    return @($open | Sort-Object Open -Descending | Select-Object -First $MaxTrackers)
}

function Test-TurnEndsBadly {
<#
.SYNOPSIS
  Classify an assistant turn ending.
.OUTPUTS
    [pscustomobject] Block(bool), Kind(none|legit|legit-wait|wait|ask|soft|handoff|prompt|closure|context|status|act|done|handoff-ok), Pattern(string)
#>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        # The turn called askQuestions. That IS the correct way to surface a
        # decision, and the tool answers within the same turn.
        [switch]$UsedAskQuestions,
        # How much of the ending to consider. The ask almost always lives in
        # the closing paragraphs; measured response length here is median 2645
        # chars, so 600 cut off most of the actual conclusion.
        [int]$TailChars = 1600,
        # Open (not completed) items on the agent's own todo list. A wait stop
        # with open todos is a stall: those items should be worked on now.
        [int]$OpenTodoCount = 0,
        # The repository the turn is running in (the harness payload's cwd). Consulted
        # ONLY when the ending claims closure and names nothing in prose, to read that
        # repo's open trackers. Empty = the check is skipped (the pre-2026-12-01 behaviour).
        [string]$RepoRoot = '',
        # Tool calls since the last user message (-1 = unknown). At or above
        # $StatusMinToolCalls a turn MUST carry the closing contract's status line;
        # below it (a question answered from one or two lookups) it is optional.
        [int]$ToolCallCount = -1,
        [int]$StatusMinToolCalls = 3,
        # The turn ran an askQuestions round, the user ANSWERED it, and no tool started
        # after the answer (read from the transcript by the hook). A DONE ending then
        # hands the user's own choice back instead of carrying it out (kind 'act').
        [switch]$AskAnsweredIdle
    )

    $none = [pscustomobject]@{ Block = $false; Kind = 'none'; Pattern = '' }
    if ([string]::IsNullOrWhiteSpace($Text)) { return $none }
    $script:LastTrackerNote = ''
    $script:LastStatusNote = ''

    # The PROSE of the ending: fenced code blocks removed, so a next-chat
    # prompt cannot hide the sentence before it, and the patterns below can see
    # the real last prose line (user 2026-11-29).
    $prose = [regex]::Replace($Text, '(?s)```.*?```', '')
    $tail = ConvertTo-AsciiFold ($prose.Substring([Math]::Max(0, $prose.Length - $TailChars)))

    # -----------------------------------------------------------------------
    # 2026-12-05 THE CLOSING CONTRACT (user: "cand chiar a terminat sa spuna ca a
    # incheiat subiectul si ca promptul poate sa fie pentru urmatoarele subiecte ...
    # sau chiar sa nu mai fie necesar alt prompt"). Measured before it, over 112
    # transcripts / 2220 endings: 101 endings were answered with a resume word and
    # 65 of them (64%) had passed this classifier as kind=none -- "state lives in
    # /memories/...", "job running ~7 h", "All green. Now mirror the gate check,
    # then commit", "pornesc iterarea 68". Twenty-five rounds of prose regexes
    # cannot enumerate every way to stop early, so the agent now DECLARES its state
    # on one machine-checked line and the declaration is held against the facts:
    #   Status: DONE | INCHEIAT   + a ```text prompt for OTHER open subjects (next topics /
    #                               open trackers / research) or "No prompt needed"
    #   Status: BLOCKED | BLOCAT  + the external fact on the same line
    #   Status: HANDOFF | PREDAT  + the ```text prompt
    #   Status: IN PROGRESS       => never a stop: keep working
    # The LAST status line in the prose wins (a status inside a fenced prompt does not count).
    #
    # 2026-12-19 (owner decision): the prompt beside DONE is for OTHER subjects only. Measured
    # the same day: the user picked "integration + real benchmark, 100 USD" in askQuestions, the
    # turn ran no tool after the answer, and it closed "Stare: INCHEIAT" with that very work as
    # the next-chat prompt - kind=done, allowed. A DONE after an ANSWERED askQuestions round with
    # nothing done since is now kind 'act'. "Stadiu" is read as a status label and "in curs" as
    # IN PROGRESS: both were written in live endings and fell through as "no status line".
    # -----------------------------------------------------------------------
    $statusMatches = [regex]::Matches((ConvertTo-AsciiFold $prose),
        '(?im)^[ \t>*_#-]*(?:status|stare|stadiu)[*_ \t]*[:\-][*_` \t]*(done|incheiat|blocked|blocat|handoff|predat|in progress|in lucru|in curs)\b[*_`]*([^\r\n]*)$')
    $hasPromptBlock = [bool]($Text -match $script:HandoffPrompt)
    if ($statusMatches.Count -gt 0) {
        $sm = $statusMatches[$statusMatches.Count - 1]
        $state = $sm.Groups[1].Value.ToLowerInvariant()
        $rest = ($sm.Groups[2].Value -replace '^[\s:.,;*_`\-]+', '').Trim()
        $afterStatus = ConvertTo-AsciiFold ($prose.Substring([Math]::Min($prose.Length, $sm.Index)))
        $noPrompt = [bool]($afterStatus -match $script:NoPromptNeeded)
        switch -regex ($state) {
            '^(in progress|in lucru|in curs)$' {
                return [pscustomobject]@{ Block = $true; Kind = 'soft'; Pattern = 'status: in progress' }
            }
            '^(blocked|blocat)$' {
                if ($rest.Length -ge 15 -or (Test-AnyPattern -Text $tail -Patterns $script:Legitimate)) {
                    return [pscustomobject]@{ Block = $false; Kind = 'legit'; Pattern = 'status: blocked + reason' }
                }
                $script:LastStatusNote = 'Your status line says BLOCKED but names no blocker. Put the external fact on the same line (what you do not hold, who holds it, what unblocks it).'
                return [pscustomobject]@{ Block = $true; Kind = 'status'; Pattern = 'status: blocked without a reason' }
            }
            '^(handoff|predat)$' {
                if ($hasPromptBlock) { return [pscustomobject]@{ Block = $false; Kind = 'handoff-ok'; Pattern = 'status: handoff + prompt' } }
                return [pscustomobject]@{ Block = $true; Kind = 'prompt'; Pattern = 'status: handoff without a prompt' }
            }
            default {
                # DONE right after an answered askQuestions round, with no tool since: the
                # answer was the instruction, so this "closure" hands the choice back.
                if ($AskAnsweredIdle) {
                    return [pscustomobject]@{ Block = $true; Kind = 'act'; Pattern = 'status: done after an answered askQuestions, nothing done since' }
                }
                # DONE. An announced next action contradicts it whatever follows.
                if (Test-AnyPattern -Text $tail -Patterns $script:StillWorking) {
                    return [pscustomobject]@{ Block = $true; Kind = 'soft'; Pattern = 'status: done + still working' }
                }
                if ($hasPromptBlock) {
                    return [pscustomobject]@{ Block = $false; Kind = 'done'; Pattern = 'status: done + prompt' }
                }
                if (-not $noPrompt) {
                    $script:LastStatusNote = 'Your status line says DONE but the message neither ships the next prompt nor says that none is needed.'
                    return [pscustomobject]@{ Block = $true; Kind = 'status'; Pattern = 'status: done without prompt decision' }
                }
                # "No prompt needed" is a claim that NOTHING is open: hold it against the
                # prose, the agent's own todos and the repo's trackers.
                $openNamed = (Test-AnyPattern -Text $tail -Patterns $script:SoftStops) -or
                    (Test-AnyPattern -Text $tail -Patterns $script:WaitPendingWork) -or $OpenTodoCount -gt 0
                if (-not $openNamed -and "$RepoRoot".Trim()) {
                    $repoOpen = @(Get-RepoOpenTrackerIds -RepoRoot $RepoRoot)
                    if ($repoOpen.Count -gt 0) {
                        $openNamed = $true
                        $script:LastTrackerNote = (@($repoOpen | ForEach-Object { "$($_.Id) ($($_.Open) open)" }) -join ', ')
                    }
                }
                if ($openNamed) {
                    return [pscustomobject]@{ Block = $true; Kind = 'closure'; Pattern = 'status: done + no prompt + work open' }
                }
                return [pscustomobject]@{ Block = $false; Kind = 'done'; Pattern = 'status: done, no prompt needed' }
            }
        }
    }
    $requireStatus = ($ToolCallCount -ge $StatusMinToolCalls)

    # Work still outstanding, judged from the prose and the agent's own list.
    # ONE signal, used by every branch below. Measured 2026-11-29: the handoff
    # branch asked only the narrow StillWorking list, so "## Ce ramane deschis
    # ... un chat nou e locul potrivit" sailed past a SoftStops cue this file has
    # carried for weeks -- and since the rule change of the same day makes a
    # closing sentence about a fresh chat the NORMAL ending, that leak became the
    # rule rather than the exception.
    $stillWorking = (Test-AnyPattern -Text $tail -Patterns $script:StillWorking)
    $outstanding = $stillWorking -or
        (Test-AnyPattern -Text $tail -Patterns $script:SoftStops) -or
        (Test-AnyPattern -Text $tail -Patterns $script:WaitPendingWork) -or
        $OpenTodoCount -gt 0

    # A genuine external blocker wins: the agent cannot make progress alone.
    foreach ($p in $script:Legitimate) {
        if ($tail -match $p) { return [pscustomobject]@{ Block = $false; Kind = 'legit'; Pattern = $p } }
    }

    # Handing off (handoff note, session memory, fresh/new chat). The rule the
    # user asked for on 2026-11-29: the next-chat prompt is REQUIRED only when
    # the closing message still names work to be done. When the agent judges
    # the goal complete -- nothing left to start "for that criterion" -- it may
    # say so plainly and ship NO prompt; a closure is allowed without one.
    # A handoff that still names work is an ESCAPE (handing off what it could
    # do here) and is blocked whether or not a prompt is present.
    $handoffTail = ConvertTo-AsciiFold ($Text.Substring([Math]::Max(0, $Text.Length - $TailChars)))

    # An exhausted context is a REAL stop, but only with a handoff note behind it
    # (user decision 2026-11-29). Without the note the turn is blocked, with a
    # reason that asks for the NOTE -- not for more work the context cannot hold.
    # NOTE: this must stay AFTER $handoffTail is assigned; placing it earlier made
    # StrictMode throw once per turn, which is how the 2026-11-29 suite caught it.
    if ($tail -match $script:ContextLimit) {
        if ($handoffTail -match $script:HandoffMention) {
            return [pscustomobject]@{ Block = $false; Kind = 'legit'; Pattern = 'context limit + handoff note' }
        }
        return [pscustomobject]@{ Block = $true; Kind = 'context'; Pattern = 'context limit without a handoff note' }
    }

    # 2026-12-01 (A2): the CLAIM (prose) is checked against the FACT (the repo tracker),
    # but only when the ending claims closure and its own prose named nothing -- the
    # 10.9 MB read must never run on an ordinary turn. When the repo has open rows the
    # claim is contradicted and $outstanding becomes true, so BOTH branches below block
    # (unless the agent declares a DIFFERENT scope and ships the prompt). The note is
    # carried to Get-StopBlockReason through $script:LastTrackerNote.
    # Markdown emphasis must not defeat the claim (2026-12-02): agents write
    # "Goal **complete**", and the literal "goal (is )?(done|complete)" missed it, so the
    # repo-tracker fact below never ran and the ending shipped without the prompt the user
    # asked for -- his own ending, verbatim. A bare sentence-initial done-word ("Done.",
    # "Gata.") is a closure claim too, or "Done. <trackers still open>" leaks the same way.
    # $tailNoEmph drops the emphasis characters so the claim matches through bold/italic.
    $tailNoEmph = $tail -replace '[*_`]', ''
    $closureClaim = [bool](($tail -match $script:ClosureJudgement) -or
        ($tailNoEmph -match $script:ClosureJudgement) -or
        ($tailNoEmph -match $script:DoneLexicon))
    if ($closureClaim -and -not $outstanding -and "$RepoRoot".Trim()) {
        $repoOpen = @(Get-RepoOpenTrackerIds -RepoRoot $RepoRoot)
        if ($repoOpen.Count -gt 0) {
            $outstanding = $true
            $script:LastTrackerNote = (@($repoOpen | ForEach-Object { "$($_.Id) ($($_.Open) open)" }) -join ', ')
        }
    }

    if ($handoffTail -match $script:HandoffMention) {
        $closure = $closureClaim
        # 2026-12-01 (user, SECOND report of the same thing): a closure CLAIM does not license
        # sending work away. The claim is prose; the work the same message NAMES is the fact.
        # Measured over the newest 250 transcripts (5306 endings): 25 endings declared the goal
        # done ("Obiectivul e incheiat si verificat") while naming open work (a tracker row, an
        # awaited land verdict, "restul sunt blocaje externe"); 24 shipped NO prompt; 13 also
        # pointed at a new chat; 5 were answered with a bare "continua". His words: "daca mai sunt
        # trackere ramase in repo, sa imi ofere promptul corect".
        #   work named, no prompt                => BLOCK (finish it here, or ship the prompt)
        #   work named, prompt, no scope framing => BLOCK (a prompt does not license the escape)
        #   work named, prompt, DIFFERENT scope  => ALLOW (the legitimate handoff he asked for)
        #   nothing named + a closure claim      => ALLOW (the closure he endorsed)
        #   nothing named + no claim             => BLOCK (a handoff that hides what it hands off)
        $hasPrompt = [bool]($Text -match $script:HandoffPrompt)
        if ($outstanding -and -not ($hasPrompt -and ($tail -match $script:OutOfScopeFraming))) {
            $kind = if ($closure) { 'closure' } else { 'handoff' }
            $pattern = if ($closure) { 'closure claim + still working' } else { 'handoff + still working' }
            return [pscustomobject]@{ Block = $true; Kind = $kind; Pattern = $pattern }
        }
        # The user's complaint (2026-11-30): an ending that SENDS HIM to a new chat must
        # either ship the ready-to-paste prompt or state plainly that the goal is done.
        # A handoff-note PATH is not the prompt -- measured: an ending that saved the
        # prompt verbatim into /memories/repo/handoffs/<x>.md and said "anything new
        # starts in a new chat" left the user with nothing to paste.
        $isNewChatCue = (Test-AnyPattern -Text $handoffTail -Patterns $script:NewChatCue) -and
            -not ($handoffTail -match $script:NewScopeFraming -or $outstanding)
        # NOTE: a closure claim does NOT exempt this. Measured on the user's own Vitals
        # ending: it said "Obiectivul ... e incheiat si verificat" AND "Pentru ele, un chat
        # nou e locul potrivit" -- i.e. it claimed the goal done while sending the REMAINDER
        # to another chat. That is exactly the message he complained about, so the only
        # exemption is the endorsed NEW-SCOPE framing ("anything new"), applied above.
        if (-not $hasPrompt -and ($isNewChatCue -or ($handoffTail -match $script:PromptAsPath))) {
            return [pscustomobject]@{ Block = $true; Kind = 'prompt'; Pattern = 'new-chat cue without a prompt' }
        }
        # Nothing outstanding, or a genuine closure: the ending may stop here.
    }

    # A CLOSURE CLAIM WHILE THE SAME MESSAGE STILL NAMES OPEN WORK -- no handoff needed.
    # (User, 2026-12-01.) Of the 25 measured endings that declared the goal done while naming
    # open work, 12 never mention a new chat at all: they say "Obiectivul e incheiat; <thing>
    # ruleaza singur / mai se asteapta verdictul", the same contradiction without the giveaway
    # word. The prose claim is not evidence; the named work is.
    if ($closureClaim -and $outstanding -and
        -not (($Text -match $script:HandoffPrompt) -and ($tail -match $script:OutOfScopeFraming))) {
        return [pscustomobject]@{ Block = $true; Kind = 'closure'; Pattern = 'closure claim + work named, no handoff' }
    }

    # Asking PROPERLY (the askQuestions tool) is not a bail-out -- but it does
    # not license stopping with work in hand either: the SoftStops and
    # StillWorking checks below still run. Measured 2026-11-29: an ending that
    # asked AND then announced "Let me read both writers." passed because the
    # old code returned early on $UsedAskQuestions.
    $asked = $UsedAskQuestions -or ($Text -match 'vscode_askQuestions|askQuestions')

    foreach ($p in $script:WaitStops) {
        if ($tail -notmatch $p) { continue }
        foreach ($q in $script:WaitPendingWork) {
            if ($tail -match $q) { return [pscustomobject]@{ Block = $true; Kind = 'wait'; Pattern = "$p && pending:$q" } }
        }
        if ($tail -notmatch $script:JobHandle) {
            return [pscustomobject]@{ Block = $true; Kind = 'wait'; Pattern = "$p && no job handle" }
        }
        if ($OpenTodoCount -gt 0) {
            return [pscustomobject]@{ Block = $true; Kind = 'wait'; Pattern = "$p && $OpenTodoCount open todo(s)" }
        }
        return [pscustomobject]@{ Block = $false; Kind = 'legit-wait'; Pattern = $p }
    }
    if (-not $asked) {
        foreach ($p in $script:Asks) {
            if ($tail -match $p) { return [pscustomobject]@{ Block = $true; Kind = 'ask'; Pattern = $p } }
        }
    }
    foreach ($p in $script:SoftStops) {
        if ($tail -match $p) { return [pscustomobject]@{ Block = $true; Kind = 'soft'; Pattern = $p } }
    }
    if (Test-AnyPattern -Text $tail -Patterns $script:StillWorking) {
        return [pscustomobject]@{ Block = $true; Kind = 'soft'; Pattern = 'still working' }
    }
    if ($requireStatus) {
        if ($AskAnsweredIdle) {
            return [pscustomobject]@{ Block = $true; Kind = 'act'; Pattern = "no status line after an answered askQuestions, nothing done since ($ToolCallCount tool call(s))" }
        }
        # A status-SHAPED line whose value is not a contract state ("Stare: PARTIAL.",
        # "Status: reverificare finalizata.") is not a missing line: name what was read, or the
        # agent rewrites the line it already wrote and is blocked again (2026-12-19: of the 88
        # "no status line" blocks of the previous six days, at least 5 carried such a line - the
        # block log keeps only a 200-char tail, so 5 is a floor).
        $looseStatus = [regex]::Matches((ConvertTo-AsciiFold $prose),
            '(?im)^[ \t>*_#-]*(?:status|stare|stadiu)[*_ \t]*[:\-][*_` \t]*([^\r\n]{1,120})')
        if ($looseStatus.Count -gt 0) {
            $read = (($looseStatus[$looseStatus.Count - 1].Groups[1].Value -replace '[*_`]', '') -split '[.;!?]|\s[-\u2013\u2014]\s', 2)[0].Trim()
            if ($read.Length -gt 40) { $read = $read.Substring(0, 40) + '...' }
            $script:LastStatusNote = "Your ending has a status line, but its value '$read' is not one of the states below, so nothing says whether the subject is closed."
            return [pscustomobject]@{ Block = $true; Kind = 'status'; Pattern = "unknown status value after $ToolCallCount tool call(s)" }
        }
        $script:LastStatusNote = "This turn ran $ToolCallCount tool call(s) and its ending carries no status line, so nothing says whether the subject is closed."
        return [pscustomobject]@{ Block = $true; Kind = 'status'; Pattern = "no status line after $ToolCallCount tool call(s)" }
    }
    return $none
}

function Get-StopBlockReason {
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('ask', 'soft', 'handoff', 'wait', 'context', 'prompt', 'closure', 'status', 'act')][string]$Kind)

    # Every literal ```text below is SINGLE-quoted on purpose: inside a double-quoted string
    # PowerShell reads "``" + "`t" + "ext", and five reasons told agents to ship a
    # "fenced `<TAB>ext prompt" until 2026-12-19.
    if ($Kind -eq 'status') {
        $why = if ($script:LastStatusNote) { "$($script:LastStatusNote)`n`n" } else { '' }
        return $why + "CLOSING CONTRACT (user 2026-12-05). If work is left that you can do here, do it now, and " +
        "dispatch independent pieces (separate files, packages, surfaces or research threads) as subagents in ONE " +
        "tool block instead of serially. When you do stop, the LAST lines of your message must be exactly one of:`n" +
        "  Status: DONE - <one sentence: the subject is closed and verified how>`n" +
        '      followed by EITHER one fenced ```text prompt for OTHER subjects that are still open (next subjects, ' +
        "open trackers, research) OR the line 'No prompt needed.' when nothing is open. The prompt never carries " +
        "the request you were given, nor the option the user picked in askQuestions: that work is done HERE.`n" +
        "  Status: BLOCKED - <the external fact: what you do not hold, who holds it, what unblocks it>`n" +
        '  Status: HANDOFF - <why this cannot continue here> followed by the fenced ```text prompt.' + "`n" +
        "  Status: IN PROGRESS is not a stop: keep working.`n" +
        "Romanian is fine: 'Stare: INCHEIAT' / 'Niciun prompt necesar.' / 'Stare: BLOCAT - ...' / 'Stare: PREDAT'. " +
        "Never write DONE next to work you could still do here, and never announce a next step and then stop."
    }

    if ($Kind -eq 'act') {
        return "You asked the user with askQuestions in this turn, they answered, and no tool ran after the " +
        "answer. Their answer IS the instruction: do the work they chose NOW, in this turn (owner decision " +
        "2026-12-19). DONE is for work that was carried out, and the fenced " + '```text' + " prompt beside DONE " +
        "is only for OTHER subjects - never the option the user just picked. If their answer was to stop or to " +
        "wait, or something you do not hold blocks the chosen work, end with 'Status: BLOCKED - <that fact>' " +
        "('Stare: BLOCAT - ...') instead."
    }

    if ($Kind -eq 'closure') {
        $trackerNote = if ($script:LastTrackerNote) { "`n`nREPO TRACKER (the fact, not the prose): the repository you are in still has open rows - $($script:LastTrackerNote). Either do the most relevant one HERE, or say in ONE line that it is a DIFFERENT subject (a separate scope) and ship the ready-to-paste prompt; a done-claim beside open repo rows is the contradiction the user reported." } else { '' }
        return "You said the goal is DONE, and in the same message you named work that is still OPEN " +
        "(a tracker row, a verdict you are awaiting, a next step). Both cannot be true, and the user " +
        "has now reported this twice: he is told that things remain and that they belong in a new " +
        "chat, and he is given nothing to paste. Pick ONE, explicitly:`n" +
        "  (a) NOT DONE YET -> do the outstanding item HERE, in this turn, then close. Do not call " +
        "it done while it is open, and do not rename it 'new work' to send it away.`n" +
        "  (b) DIFFERENT SCOPE (another subject, or blocked on something you do not hold) -> say in " +
        "ONE line that the remaining items are a different subject, refresh the handoff note under " +
        "/memories/repo/handoffs/<yyyy-MM-dd>-<slug>.md, and ship the ready-to-paste prompt NOW, " +
        'inline, as ONE fenced ```text block: the goal, where the state lives by exact path, what is ' +
        "VERIFIED vs OPEN with the tracker ids, the Done means, and the constraints that must survive " +
        "the reset. A path to the note is NOT the prompt: the user cannot paste a path.`n" +
        "Never do both halves of the contradiction: no 'done' claim next to a list of open items." + $trackerNote
    }

    if ($Kind -eq 'prompt') {
        return "You told the user to continue in a NEW chat, but you did not give them the prompt " +
        "to paste and you did not say the goal is complete. Both halves are required from you: " +
        "either (a) say plainly, in one sentence, that the goal is done and that anything NEW can " +
        "begin in a fresh chat -- no prompt block is needed then; or (b) if continuation really " +
        'belongs in a new chat, ship the ready-to-paste prompt inline, as ONE fenced ```text block ' +
        "containing the goal, where the state lives by exact path, what is verified vs open, the " +
        "Done means, and the constraints that must survive the reset. A path to a handoff note is " +
        "NOT the prompt: the user cannot paste a path."
    }

    if ($Kind -eq 'context') {
        return "Your context is exhausted -- that IS a legitimate stop, but only with something to " +
        "resume from. Write (or refresh) the handoff note NOW: the exact path under " +
        "/memories/repo/handoffs/<yyyy-MM-dd>-<slug>.md, what is DONE and verified, what is still open " +
        "with its tracker id, and the one next command. Then close in one sentence saying the goal's " +
        "state plainly -- do NOT ship a next-chat prompt block for work you could still finish here."
    }

    if ($Kind -eq 'wait') {
        return "You ended the turn to wait for a background job while other work remains. " +
        "A background job is not a pause: keep working on every independent item now (open " +
        "todos, ripple surfaces, tests, docs, reviewing your diff). Progress checks do not block: " +
        "jobs.ps1 list is instant, and agentq status/since list the jobs that FINISHED since your " +
        "last check. Waiting is the LAST resort (2026-12-17): call wait-job.ps1 only when nothing " +
        "else is left AND the verdict blocks your next step, and start with a SHORT bound: " +
        "pwsh -NoProfile -File `$HOME\.copilot\bin\wait-job.ps1 -Log <log> -Done '<marker>' -MaxMin 2 " +
        "(DONE/STALLED/TIMEOUT). An exit 3 (still running) on a healthy job is the normal answer: " +
        "go do other work instead of calling it again. If it STALLS or runs past 2x its expected " +
        "time, investigate " +
        "(log tail, process tree, agentq status) and fix the cause. End the turn on a job only " +
        "after that, naming the job id and log. When you finally close, do it the way the user " +
        "asked on 2026-11-29: a genuine decision goes in ONE askQuestions round (ideas as " +
        "options, one recommended, free-form question last), never a prose list of what is left."
    }

    if ($Kind -eq 'handoff') {
        return "Close the turn the way the user asked on 2026-11-29: do the outstanding work " +
        "HERE first, and if something genuinely needs their decision, put it in ONE askQuestions " +
        "round -- the new ideas as options (exactly one marked recommended, with the cost of the " +
        "others) plus a free-form LAST question 'anything else to add, correct, or that I have " +
        "misunderstood?' -- then apply whatever is ticked and finish. A prose list of what is " +
        "left, or a next-chat prompt for work you could do here, is not a closure. " +
        "If you still tell the user to continue in a new chat, ship the ready-to-paste prompt " +
        'inline (one fenced ```text block); a handoff-note PATH is not the prompt - he cannot ' +
        "paste a path (2026-11-30). " +
        "Your closing message hands off work that is STILL OUTSTANDING (a handoff note, " +
        "session memory, or a fresh/new chat) while the message itself still names things to do. " +
        "Do that work HERE, in this turn, instead of handing it off. The next-chat prompt is " +
        "REQUIRED only when work truly remains for the next chat AND you cannot do it here. If " +
        "instead the goal is genuinely complete and you are recommending that nothing more be " +
        "started for it, then do NOT ship a prompt block: say plainly, in THIS chat, that the " +
        "goal is done and that anything NEW can start in a fresh chat -- keep any note you " +
        "wrote, drop the prompt. Before ending, name any project tracker or task still open."
    }

    if ($Kind -eq 'ask') {
        return "You ended the turn asking permission, or handing a decision back in prose. " +
        "Do not do that. If the next step is implied by the request, just do it. If you " +
        "genuinely need a decision -- including approval for something risky -- call the " +
        "askQuestions tool: it returns the answers INSIDE this same turn, so asking costs " +
        "you nothing and ending the turn costs a full round trip. Mark one option as " +
        "recommended and say why. Then keep working in the same turn. Only stop without " +
        "asking if you are truly blocked by something outside this machine, and then state " +
        "that blocker as a fact."
    }

    return "If (and ONLY if) what is left is genuinely outside this machine -- the owner, " +
    "Apple, a console, a credential you do not hold -- say so as ONE plain fact line and do " +
    "not also ship a 'what remains' heading or a new-chat cue: that is a legitimate ending. " +
    "Otherwise close with an askQuestions round if a decision is the user's to make (ideas as " +
    "options, one recommended, free-form question last), then finish. " +
    "Your closing message names work that is still outstanding, so the turn is not " +
    "finished. Do that work now instead of reporting it -- including anything you " +
    "deferred, called minor, or nominated as the next step. Naming the next task is not " +
    "doing it. If proceeding needs a decision or an approval from the user, do NOT end " +
    "the turn for it: call the askQuestions tool, which answers within this turn, then " +
    "carry on. Keep going until nothing remains, then run the verifying command and show " +
    "its output. If a project tracker or task list still has open items, name them before " +
    "you stop -- and only if the goal is truly complete, say plainly that anything new " +
    "belongs in a fresh chat, WITHOUT pushing a next-chat prompt block."
}

<#
.SYNOPSIS
  Read the raw signals of an ending: does it ship a next-chat prompt, does it
  mention a handoff / new chat, and does its prose still announce outstanding
  work. Exported so measurement scripts do not have to reach into module scope
  (a caller's $script:HandoffPrompt is empty, which once made "all endings had
  a prompt" a measurement artifact).
#>
function Get-StopSignals {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [int]$TailChars = 1600
    )
    $prose = [regex]::Replace($Text, '(?s)```.*?```', '')
    $proseTail = ConvertTo-AsciiFold ($prose.Substring([Math]::Max(0, $prose.Length - $TailChars)))
    $handoffTail = ConvertTo-AsciiFold ($Text.Substring([Math]::Max(0, $Text.Length - $TailChars)))
    [pscustomobject]@{
        HasPrompt     = [bool]($Text -match $script:HandoffPrompt)
        HasHandoff    = [bool]($handoffTail -match $script:HandoffMention)
        StillWorking  = (Test-AnyPattern -Text $proseTail -Patterns $script:StillWorking)
        Outstanding   = ((Test-AnyPattern -Text $proseTail -Patterns $script:StillWorking) -or
                         (Test-AnyPattern -Text $proseTail -Patterns $script:SoftStops) -or
                         (Test-AnyPattern -Text $proseTail -Patterns $script:WaitPendingWork))
        Closure       = [bool]($proseTail -match $script:ClosureJudgement)
        ContextLimit  = [bool]($proseTail -match $script:ContextLimit)
        NewChatCue    = [bool]($handoffTail -match $script:NewChatCue)
        PromptAsPath  = [bool]($handoffTail -match $script:PromptAsPath)
        ProseTail     = $proseTail
        PatternCount  = @($script:StillWorking).Count
    }
}

Export-ModuleMember -Function Test-TurnEndsBadly, Get-StopBlockReason, Get-StopSignals, Get-RepoOpenTrackerIds
