# CI execution time

## One recommendation

Group pull requests in ci.yml by workflow and PR number and cancel superseded runs. Give master pushes unique groups and leave the serialized manual release alone. Savings depend on overlap. A stale run with 60 seconds left on each of three active jobs costs 180 runner-seconds before cancellation overhead. With no overlap the saving is zero. Queue time is excluded.

For scale, skipping one complete offline Cort invocation saves 2.385484 seconds at the Cloud VM median. This measures only the test process. Hosted runner timings are unavailable.

## Cache and build checks

Both Emacs jobs fetch pinned Keg source with depth one. In a temporary directory the workflow init, remote add, fetch and detached checkout took 0.804668 seconds. Local revision verification and checkout took 0.011809 seconds. The 0.792859 second difference per job excludes cache transfer and setup, so a dedicated Keg cache has no demonstrated net saving.

There is no explicit Nix store or ELPA cache. Measure restore costs and hit rates before adding either. The Nix shell includes elsmith, with no explicit Cargo install or single-job limit. Format, wrapper build and flake checks cover distinct outputs and share the job store. The Emacs matrix covers 31.1 and snapshot. Make shares the deps prerequisite. Release verification covers a version-modified tree.

CI timeouts are 15 and 20 minutes. Release timeouts are 30, 10 and 10 minutes. All uses entries have release tags. Workflows and actions.lock stay unchanged.
