//! Shader-surface WGSL composition and validation.
//!
//! A shader surface is a texture the compositor renders from a fragment
//! shader that defines `fn mainImage(fragCoord: vec2<f32>) -> vec4<f32>`.
//! A generated prelude declares the GPU interface at set 0 (the uniform
//! block at binding 0, `iChannel0` and its sampler at bindings 1 and 2), one
//! accessor function per user uniform, and an entry point that flips
//! `fragCoord` to a y-up origin at the bottom left.

use std::fmt::Write;

/// Which generated prelude a user shader was written against.
///
/// An enum rather than a version number: [`compose_surface_wgsl`] matches on
/// it, so a contract without a prelude to compose it against does not compile.
#[non_exhaustive]
#[derive(Clone, Copy, Debug, Default, Eq, Hash, Ord, PartialEq, PartialOrd)]
pub enum SurfaceContract {
    /// `iResolution` and eight user `vec4` slots in one uniform block at
    /// `@group(0) @binding(0)`, `iChannel0` and its sampler at bindings 1-2,
    /// y-up `fragCoord`, and one `u_<name>()` accessor per user uniform in
    /// declaration order.
    #[default]
    V1,
}

/// Number of user `vec4<f32>` uniform slots in the prelude's `custom` array.
pub(crate) const SURFACE_USER_UNIFORM_SLOTS: usize = 8;

/// The uniform block as the CPU packs it. [`uniform_block`] declares the same
/// members in WGSL; a test compares the byte offsets naga gives them.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, bytemuck::Pod, bytemuck::Zeroable)]
pub(crate) struct SurfaceUniforms {
    pub i_resolution: [f32; 4],
    pub custom: [[f32; 4]; SURFACE_USER_UNIFORM_SLOTS],
}

/// Uniform-buffer size in bytes.
pub(crate) const SURFACE_UNIFORM_BYTES: u64 = size_of::<SurfaceUniforms>() as u64;

/// Why a user shader was refused before any GPU saw it.
///
/// [`TooManyUniforms`](Self::TooManyUniforms) is the one refusal a caller can
/// act on differently — it is about the request, not the source — and it was
/// previously distinguishable only by matching the text of a `format!`.
#[non_exhaustive]
#[derive(Debug, thiserror::Error)]
pub enum ShaderValidationError {
    #[error("too many uniforms: {given} given, {slots} slots available", slots = SURFACE_USER_UNIFORM_SLOTS)]
    TooManyUniforms { given: usize },
    /// naga's span-annotated diagnostic, kept as text: it is already the
    /// explanation, and re-typing it would discard the spans that make it one.
    #[error("{0}")]
    Rejected(String),
}

/// Initial value for one user uniform: a name, up to four components, and the
/// component count (1..=4) that picks the accessor's WGSL type
/// (f32/vec2/vec3/vec4).
#[derive(Clone, Debug, PartialEq)]
pub struct SurfaceUniformInit {
    pub name: String,
    pub value: [f32; 4],
    pub components: u8,
}

/// WGSL identifier for a user uniform name: non-alphanumerics become `_`,
/// prefixed `u_` (`speed` -> `u_speed`, `my-color` -> `u_my_color`).
#[must_use]
pub fn uniform_accessor_name(name: &str) -> String {
    let mut ident = String::with_capacity(name.len() + 2);
    ident.push_str("u_");
    for ch in name.chars() {
        if ch.is_ascii_alphanumeric() {
            ident.push(ch);
        } else {
            ident.push('_');
        }
    }
    ident
}

/// The WGSL declaration of [`SurfaceUniforms`].
fn uniform_block(out: &mut String) {
    let _ = writeln!(out,
        "struct RomacsUniforms {{\n\
         \x20   // xy: surface size in physical pixels; z: scale factor.\n\
         \x20   iResolution: vec4<f32>,\n\
         \x20   // User uniform slots, reached through the u_<name>() accessors.\n\
         \x20   custom: array<vec4<f32>, {SURFACE_USER_UNIFORM_SLOTS}>,\n\
         }}"
    );
}

fn accessors(out: &mut String, uniforms: &[(String, u8)]) {
    for (slot, (name, components)) in uniforms.iter().enumerate().take(SURFACE_USER_UNIFORM_SLOTS) {
        let ident = uniform_accessor_name(name);
        let (ty, swizzle) = match components {
            1 => ("f32", ".x"),
            2 => ("vec2<f32>", ".xy"),
            3 => ("vec3<f32>", ".xyz"),
            _ => ("vec4<f32>", ""),
        };
        let _ = writeln!(out, "fn {ident}() -> {ty} {{ return u.custom[{slot}]{swizzle}; }}");
    }
}

/// The full-screen triangle every surface draws.
const SURFACE_VERTEX: &str = "@vertex\n\
         fn romacs_vs_main(@builtin(vertex_index) romacs_vi: u32) -> @builtin(position) vec4<f32> {\n\
         \x20   var romacs_pos = array<vec2<f32>, 3>(\n\
         \x20       vec2<f32>(-1.0, -1.0), vec2<f32>(3.0, -1.0), vec2<f32>(-1.0, 3.0));\n\
         \x20   return vec4<f32>(romacs_pos[romacs_vi], 0.0, 1.0);\n\
         }\n";

/// Compose the full WGSL module: generated prelude + the user source.
///
/// `uniforms` lists `(name, components)` in slot order. WGSL module-scope
/// declarations are order-independent, so the prelude's fragment entry may
/// call `mainImage` before the user source defines it.
#[must_use]
pub fn compose_surface_wgsl(
    user_source: &str,
    uniforms: &[(String, u8)],
    contract: SurfaceContract,
) -> String {
    match contract {
        SurfaceContract::V1 => compose_surface_wgsl_v1(user_source, uniforms),
    }
}

fn compose_surface_wgsl_v1(user_source: &str, uniforms: &[(String, u8)]) -> String {
    let mut src = String::with_capacity(user_source.len() + 1024);
    src.push_str("// ---- romacs shader-surface prelude v1 (generated) ----\n");
    uniform_block(&mut src);
    src.push_str(
        "@group(0) @binding(0) var<uniform> u: RomacsUniforms;\n\
         // Another surface's texture; unbound, it samples transparent black.\n\
         @group(0) @binding(1) var iChannel0: texture_2d<f32>;\n\
         @group(0) @binding(2) var iChannel0Sampler: sampler;\n",
    );
    accessors(&mut src, uniforms);
    src.push_str(SURFACE_VERTEX);
    src.push_str(
        "@fragment\n\
         fn romacs_fs_main(@builtin(position) romacs_pos: vec4<f32>) -> @location(0) vec4<f32> {\n\
         \x20   // fragCoord's origin is the bottom left, y up.\n\
         \x20   return mainImage(vec2<f32>(romacs_pos.x, u.iResolution.y - romacs_pos.y));\n\
         }\n\
         // ---- user source ----\n",
    );
    src.push_str(user_source);
    src.push('\n');
    src
}

/// Compose and validate a user shader with naga (parse + full validation, no
/// GPU device needed). Returns the composed module source on success.
///
/// # Errors
///
/// Returns [`ShaderValidationError::TooManyUniforms`] when the slot count
/// is exceeded, or [`ShaderValidationError::Rejected`] with naga's diagnostic.
pub fn validate_surface_wgsl(
    user_source: &str,
    uniforms: &[(String, u8)],
    contract: SurfaceContract,
) -> Result<String, ShaderValidationError> {
    check_uniform_count(uniforms)?;
    let source = compose_surface_wgsl(user_source, uniforms, contract);
    let module = naga::front::wgsl::parse_str(&source).map_err(|err| {
        ShaderValidationError::Rejected(err.emit_to_string_with_path(&source, "surface.wgsl"))
    })?;
    validate_module(&module, source)
}

fn check_uniform_count(uniforms: &[(String, u8)]) -> Result<(), ShaderValidationError> {
    if uniforms.len() > SURFACE_USER_UNIFORM_SLOTS {
        return Err(ShaderValidationError::TooManyUniforms {
            given: uniforms.len(),
        });
    }
    Ok(())
}

fn validate_module(module: &naga::Module, source: String) -> Result<String, ShaderValidationError> {
    let mut validator = naga::valid::Validator::new(
        naga::valid::ValidationFlags::all(),
        naga::valid::Capabilities::default(),
    );
    validator.validate(module).map_err(|err| {
        ShaderValidationError::Rejected(err.emit_to_string_with_path(&source, "surface.wgsl"))
    })?;
    Ok(source)
}

#[cfg(test)]
mod tests;
