# Stateful behavior and performance

For stateful or asynchronous requirements, derive the relevant sequence from the contract. Inspect intermediate outputs, transition conditions, ordering and side effects; include timing and synchronization when material. Correct endpoints do not establish the behavior between them. Match observations to the state and version being assessed.

When cost, capacity or responsiveness matters, define a representative workload and metrics from the requirement. Record environment, scale and observation interval. Measure relevant latency, throughput, resource consumption, variability or stalls before attributing a bottleneck; locate the costly boundary or operation before optimizing. Compare changes under equivalent conditions. Component cost, accelerated clocks and substituted environments establish only the scope actually measured.

When results conflict or repeat, hold inputs and conditions fixed to distinguish product, test-driver and environment explanations. Preserve important counterevidence and tested versions. Choose a discriminating check instead of collecting repeated equivalent output. Change an expected result only for a requirement-based reason. Another passing observation does not resolve a different failure.
