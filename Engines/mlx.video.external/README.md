# Video package engine

One signed implementation handles all four installed recipes. Each deployment is restricted to the
exact execution revision in its declaration. In-process admission checks the source paths, file sizes,
pack marker, frame identities and filesystem seal. Python additionally checks full tensor inventories
and the pinned upstream implementation before execution. No application command line is accepted.

The host owns one process group. It sends a bounded task with the digest of the frozen request to
`Python/app_video_driver.py`. Native progress stays private to that process and is validated before
producing ordered `d-engine/1` events. The host waits for the entire group to drain, verifies the
originals, the private frames and the pack again, and uses Apple frameworks to encode the result.
A failed or cancelled run still performs those checks. Unconfirmed cleanup keeps the compute lease.

`Tests/PackMigrationProbe.swift` compares inputs using a fresh output directory. Real execution
requires an explicitly selected installed pack and verified runtime. The CPU fixtures only exercise
publication, admission, progress and process ownership. Their sparse files have the declared lengths
and no usable model tensors. Never run them on a volume which eagerly allocates sparse file ranges.
