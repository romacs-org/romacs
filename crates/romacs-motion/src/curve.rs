//! The curves things move along, as pure functions of the seconds since
//! they started: of what a motion is, its owner says.

/// A second-order spring's share of the way at T, from rest: of undamped
/// angular frequency OMEGA and damping ratio ZETA, both over zero. An
/// under-damped one passes 1.
#[must_use]
pub fn spring(omega: f32, zeta: f32, t: f32) -> f32 {
    if t <= 0.0 {
        return 0.0;
    }
    let error = if zeta < 1.0 {
        let damped = omega * (1.0 - zeta * zeta).sqrt();
        let envelope = (-zeta * omega * t).exp();
        envelope * ((damped * t).cos() + zeta * omega / damped * (damped * t).sin())
    } else if (zeta - 1.0).abs() < f32::EPSILON {
        (1.0 + omega * t) * (-omega * t).exp()
    } else {
        let root = omega * (zeta * zeta - 1.0).sqrt();
        let fast = -zeta * omega + root;
        let slow = -zeta * omega - root;
        let a = slow / (slow - fast);
        a * (fast * t).exp() + (1.0 - a) * (slow * t).exp()
    };
    1.0 - error
}

/// The share left at T of what shrinks at RATE a second.
#[must_use]
pub fn decay(rate: f32, t: f32) -> f32 {
    (-rate * t).exp()
}
