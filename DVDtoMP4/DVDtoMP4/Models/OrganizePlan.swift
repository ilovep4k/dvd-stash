import Foundation

/// Which phases one Organize run does.
///
/// Organize is the hands-free button, and on a folder nobody has touched it
/// must stay that way — one press, no questions, four steps. On a folder that
/// is ALREADY organized the same press re-runs the whole pipeline, and that is
/// a different act: the disc pass costs minutes to re-answer a question whose
/// answer never changes, and Detect Scenes overwrites `rip-choices.json` with
/// a fresh guess, which is how hand-marked boundaries and pinned performers
/// disappear. So a re-run carries a plan — the steps the user actually asked
/// for — and a first run carries none.
///
/// The plan OVERRIDES the guards, in BOTH directions, and that is the whole
/// point. `needsScan` / `needsMetadata` answer "is this missing?", which is
/// the right question for the hands-free path and the wrong one for a re-run:
/// "re-sync the metadata" is precisely a request to redo work that is already
/// there, and "don't scan" is a request to skip work that is already done.
struct OrganizePlan {
    /// The steps the user picked, or nil for the hands-free run.
    var steps: Set<ConversionViewModel.OrganizeStep>?

    /// One press, everything the project turns out to need. The first-run path.
    static let automatic = OrganizePlan(steps: nil)

    /// What a re-run offers by default: tidy the folder and re-sync the
    /// metadata. Scanning is off because a disc's titles don't change, and
    /// scene detection is off because it throws away the existing scene plan.
    static let rerunDefault = OrganizePlan(steps: [.tidy, .metadata])

    /// Does this run do `step`?
    ///
    /// Without a plan, `auto` — the pipeline's own "is it missing?" test —
    /// decides, exactly as it did before plans existed. With one, the user's
    /// list decides and `auto` is not consulted at all.
    func runs(_ step: ConversionViewModel.OrganizeStep,
              auto: @autoclosure () -> Bool) -> Bool {
        guard let steps else { return auto() }
        return steps.contains(step)
    }

    #if DEBUG
    static let selfTest: Void = {
        // No plan: auto decides, both ways round.
        assert(automatic.runs(.scan, auto: true))
        assert(!automatic.runs(.scan, auto: false))

        // A plan decides instead — including asking for work `auto` says is
        // already done (a re-sync), and refusing work `auto` says is missing
        // (skipping the disc pass on a project that has no scan yet).
        let plan = OrganizePlan(steps: [.metadata])
        assert(plan.runs(.metadata, auto: false))
        assert(!plan.runs(.scan, auto: true))

        // And `auto` is never even evaluated when a plan exists — it is a
        // filesystem question, and asking it is the cost the plan avoids.
        var asked = false
        _ = plan.runs(.tidy, auto: { asked = true; return true }())
        assert(!asked)

        // The re-run default is the cheap, non-destructive half.
        assert(!rerunDefault.runs(.scan, auto: true))
        assert(!rerunDefault.runs(.scenes, auto: true))
        assert(rerunDefault.runs(.tidy, auto: false))
        assert(rerunDefault.runs(.metadata, auto: false))

        // An empty plan is a run that does nothing, not a run that does
        // everything — the difference between "I unticked them all" and "no
        // plan given", which are the same value if nil isn't kept distinct.
        assert(!OrganizePlan(steps: []).runs(.tidy, auto: true))
    }()
    #endif
}
