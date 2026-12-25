use super::*;

const TRIVIAL_WGSL: &str = "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
    return vec4<f32>(u.iResolution.xy, 0.0, 1.0);
}";

/// The uniform block naga built, as `(member name, byte offset)` plus the
/// struct's byte span — the layout the GPU will actually use.
fn naga_block_layout(module: &naga::Module) -> (Vec<(String, usize)>, u32) {
    let uniform = module
        .global_variables
        .iter()
        .map(|(_, global)| global)
        .find(|global| {
            global.space == naga::AddressSpace::Uniform
                && matches!(
                    module.types[global.ty].inner,
                    naga::TypeInner::Struct { .. }
                )
        })
        .expect("prelude declares a uniform block");
    match &module.types[uniform.ty].inner {
        naga::TypeInner::Struct { members, span } => (
            members
                .iter()
                .map(|member| {
                    (
                        member.name.clone().expect("block members are named"),
                        member.offset as usize,
                    )
                })
                .collect(),
            *span,
        ),
        _ => unreachable!("filtered to structs above"),
    }
}

#[test]
fn the_prelude_and_the_packed_struct_put_every_member_at_the_same_byte_offset() {
    // If this is false the packer writes correct values to the wrong places,
    // and nothing else notices: each layout is valid on its own.
    let wgsl = compose_surface_wgsl(TRIVIAL_WGSL, &[], SurfaceContract::V1);
    let module = naga::front::wgsl::parse_str(&wgsl).expect("prelude parses");
    let (members, span) = naga_block_layout(&module);
    let expected = [
        ("iResolution", std::mem::offset_of!(SurfaceUniforms, i_resolution)),
        ("custom", std::mem::offset_of!(SurfaceUniforms, custom)),
    ];
    assert_eq!(members, expected.map(|(name, offset)| (name.to_owned(), offset)));
    assert_eq!(u64::from(span), SURFACE_UNIFORM_BYTES);
}
