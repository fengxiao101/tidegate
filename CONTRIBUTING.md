# Contributing

Tidegate is not open source (see [LICENSE](LICENSE)). By sending a change,
you agree that the copyright holder may use, relicense and sell it as part of
Tidegate.

Run every check before sending a change:

```bash
./check-all.sh                 # tests, static checks, parity, fuzzer (~1 min)
./check-all.sh --containers    # plus real nftables, OpenWrt and systemd (~3 min)
./check-all.sh --mutations     # plus the negative controls (~20 min)
```

Four rules matter more than style:

1. **Never weaken a block silently.** If something cannot be enforced, fail
   closed and say so loudly. A blocker that quietly stops blocking is worse
   than none, because it is trusted.
2. **A new test must be shown to fail.** Add a mutation for it to
   `shared/conformance/mutation_check.py`: a one-line break of the code it
   protects. Run `python3 shared/conformance/mutation_check.py --match "<its
   description>"` and see it caught. More than once here, a passing test
   turned out not to test anything.
3. **The two layers agree through fixtures, not shared code.** A rule both
   layers enforce (schedules, unlock costs, policy errors) goes in
   `shared/conformance/` and both test suites run it.
4. **Anything that changes a firewall or the network gets a dry run** that
   prints what it would do, and a written way back.

Code style and comments: [CLAUDE.md](CLAUDE.md) sections 2 and 3 (written for
the AI assistant that helped build this, and they apply to everyone).
Reporting a way around the block: [SECURITY.md](SECURITY.md).
