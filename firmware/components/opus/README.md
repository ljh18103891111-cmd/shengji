# libopus (fixed point)

Source: Xiph.Org libopus v1.5.2, commit
`ddbe48383984d56acd9e1ab6a090c54ca6b735a6`, copied from
`https://github.com/xiph/opus`. License: BSD 3-Clause (see `opus/COPYING`).

Built with `FIXED_POINT=1`, `VAR_ARRAYS=1`, `DISABLE_FLOAT_API=1`; only the
portable C source list from the upstream fixed-point build is compiled. The
host test build uses the same source list and defines, so the delivered encoded
samples come from the same fixed-point encoder core as the firmware.
