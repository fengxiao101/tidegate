# Conformance fixtures

The policy schema is implemented twice — Python on the Tidegate box, Swift on
macOS — and a third time if the iOS app happens. `CLAUDE.md` calls that the
repetition trap: two implementations of "is this blocked right now?" is two
chances to be wrong, and the failure is silent. A schedule that quietly
disagrees between layers looks exactly like one that works.

These files are the contract. Every implementation loads them and must produce
the stated answers. Drift becomes a failing test instead of a surprise.

**These are hand-written from the spec, not generated from any
implementation.** Generating them would encode whatever the generator already
does, bugs included, and prove only that the code agrees with itself.

| File | What it pins down | Run by |
|------|-------------------|--------|
| `schedule-cases.json` | Which clients are blocked at a given instant, and when that next changes | `test_conformance.py`, `ConformanceTests` |
| `policy-errors.json` | Policies every implementation must *refuse*, and a substring the error must contain | `test_conformance.py`, `ConformanceTests` |
| `policy-warnings.json` | Policies that load but get a warning (no timezone, a one-family client, …) | `test_conformance.py`, `ConformanceTests` |
| `lock-cases.json` | The unlock state machine: request, wait, confirm, expire, emergencies | `test_conformance.py`, `LockConformanceTests` |
| `ledger-cases.json` | How the audit ledger is read, damaged lines included | `test_ledger_conformance.py`, `LedgerConformanceTests` |
| `strictness-cases.json` | Whether a new policy is at least as strict as an old one (the install gate) | `test_conformance.py`, `ConformanceTests` |
| `sweep-policy-midnight.json` | A second policy for the parity sweep, with windows across midnight | `parity_sweep.py` |
| `parity_sweep.py` | That the two layers *agree* at moments nobody wrote a case for | `check-all.sh` |
| `parser_fuzz.py` | That malformed policies are refused alike, never crash, never half-load | `check-all.sh` |
| `_common.py` | What those two share: the repository root and the Mac CLI they compare against | `parity_sweep.py`, `parser_fuzz.py` |
| `mutation_check.py` | That each case can fail: it breaks the code and expects a test to notice | `check-all.sh --mutations` |

`policy-errors.json` matters as much as the positive cases: an implementation
that silently accepts a malformed window is worse than one that crashes,
because the window then quietly never fires.

### The two questions a case can ask

`expect` is required: the mode per client. `expect_minutes_until_change` is
optional, the same shape, and says how many minutes until that mode changes —
`null` for "nothing within the horizon", which both layers default to two
days.

The second question exists because the mode alone cannot catch an error in the
*distance* to the next boundary, and that distance is what the Mac daemon
sleeps on and what the UI counts down. One such error shipped: the box walked
the wall clock, so on the night the clocks move it claimed a block ends an
hour before it does. A case that crosses spring-forward now pins it, and
`mutation_check.py` reinstates that bug to prove the case catches it.

Work these out by hand. A countdown is easy to get from a running
implementation and that number would prove nothing.

## Adding a case

Describe the behaviour you want, not what the code does. If an implementation
fails a new case, decide which is wrong before changing either — that decision
is the whole value of having the file.

Every `at` is an instant written in UTC with an explicit `Z`, so no case
depends on the reader's local zone. The reference week starts Monday
2026-12-07.

The fixture *policies* are a different matter. Most use `"timezone": "UTC"`
because that keeps the arithmetic readable, but three deliberately do not —
`evening_new_york`, `morning_new_york_dst` and `saturday_tokyo`. They exist
because while every policy was UTC, an implementation that ignored the
policy's timezone entirely passed all 20 cases. Their expected answers are
chosen to differ from what a UTC-reading or fixed-offset implementation would
produce, so they fail for the right reason rather than passing by luck:

- the local date falls on a different weekday from the UTC date;
- `09:00` local means a different instant in EST than in EDT;
- a zone ahead of UTC, where the local date runs ahead of the UTC one.

## Proving the fixtures can fail

`mutation_check.py` breaks each implementation in plausible ways — boundary
inclusion, midnight crossing, the week wrap, mode precedence, client scoping,
Foundation's 1=Sunday weekday numbering, the policy timezone, and many more
since — and checks that some test notices:

```
python3 shared/conformance/mutation_check.py             # every mutation
python3 shared/conformance/mutation_check.py swift       # one layer
python3 shared/conformance/mutation_check.py --match X   # those named X
python3 shared/conformance/mutation_check.py --anchors   # each still aims (seconds)
```

Until none survive, a passing fixture file means nothing: it could be agreeing
with whatever the code happens to do. Add a mutation whenever you add a case
or a test. A mutant that makes the suite hang is reported as HUNG, not caught:
the test should fail instead of waiting.

It rewrites source files in place and restores them in a `finally`. Run
nothing else against the tree while it runs.

## The sweep, which is not the same thing

```
python3 shared/conformance/parity_sweep.py             # needs the Swift build
```

The fixtures say what the spec *means*. `parity_sweep.py` says only that the
two layers *agree* — at every half hour across three 8-day spans, two of them
crossing a DST transition in `America/New_York`, for two policies. Two answers
compared at each moment, the mode and the countdown; it prints the total.

It cannot tell you either layer is right; both could be wrong together. What
it catches is disagreement at moments nobody thought to write a case for,
which is where the fixtures are weakest. Checked both ways: mutating the Swift
weekday conversion makes it fail immediately and name the local times.

## Empty files fail loudly

The runners assert each fixture is non-empty, because a file that failed to
load would otherwise make every generated test vanish while the suite stayed
green — the worst available outcome.
