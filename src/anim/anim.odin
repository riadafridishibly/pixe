package anim

import "core:math"

// Recent (time, delta) samples for estimating release velocity of a drag.
Velocity_Tracker :: struct {
	time:  [64]f64,
	delta: [64]f32,
	head:  int,
	count: int,
}

tracker_reset :: proc(t: ^Velocity_Tracker) {
	t.head = 0
	t.count = 0
}

tracker_add :: proc(t: ^Velocity_Tracker, time: f64, delta: f32) {
	t.time[t.head] = time
	t.delta[t.head] = delta
	t.head = (t.head + 1) % len(t.time)
	t.count = min(t.count + 1, len(t.time))
}

// Sum of deltas in the last `window` seconds divided by the time they span.
tracker_velocity :: proc(t: ^Velocity_Tracker, now: f64, window := 0.08) -> f32 {
	total: f32
	first := now
	n := 0
	for i in 0 ..< t.count {
		k := (t.head - 1 - i + len(t.time)) % len(t.time)
		if t.time[k] < now - window do break
		total += t.delta[k]
		first = t.time[k]
		n += 1
	}
	elapsed := now - first
	if n < 2 || elapsed <= 0.001 do return 0
	return total / f32(elapsed)
}

// Exponential friction tuned as "keep `per_frame` of the velocity every 1/60 s",
// so the feel is the same at 60 and 120 Hz.
friction :: proc(v: f32, dt: f32, per_frame: f32 = 0.98) -> f32 {
	return v * math.pow(per_frame, dt * 60)
}

// Advances a damped spring pulling x toward 0 by `dt`, using semi-implicit
// Euler sub-steps of at most 1/120 s. A single step goes unstable once
// omega * dt gets near 0.8 (a 33 ms frame at omega 25).
spring_step :: proc(x, v: ^f32, dt: f32, omega: f32 = 25, zeta: f32 = 1) {
	steps := max(1, int(math.ceil(dt * 120)))
	h := dt / f32(steps)
	for _ in 0 ..< steps {
		accel := -omega * omega * x^ - 2 * zeta * omega * v^
		v^ += accel * h
		x^ += v^ * h
	}
}
