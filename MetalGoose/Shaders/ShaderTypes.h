// Types and constants shared by the Metal shaders and Swift (through the bridging header).

#ifndef MGShaderTypes_h
#define MGShaderTypes_h

typedef struct {
    float sharpness;
} SharpenParams;

typedef struct {
    float threshold;
    int maxSearchSteps;
} AntiAliasParams;

typedef struct {
    /// Where between the two captures the generated image sits, 0 at the first and 1 at the second.
    float phase;
    /// How far the content may have moved between the captures, as the change between them over the contrast around it,
    /// before the generated image is left alone.
    float motion;
    /// A change between the captures, as a share of the full range, that is noise rather than motion: added to the
    /// contrast, so that a flat patch is not judged by a ratio of two tiny numbers.
    float noiseFloor;
} StabilityBlendParams;

typedef struct {
    /// Levels of the full range the generated colour may stray outside what the two captures hold along the motion.
    float tolerance;
    /// The captures' disagreement along the motion, as a share of the full range, from which the motion is not trusted,
    /// and the one at which it is not trusted at all.
    float distrustFrom;
    float distrustAt;
    /// How far, where the motion is not trusted, the image goes over to the capture along it rather than MetalFX's.
    float fallback;
} RectifyParams;

/// The motion field is summarised over a fixed square grid of tiles, one thread per
/// tile, inside a single threadgroup. The Swift side dispatches exactly this many.
#define MG_MOTION_GRID 16

/// `blendTowardCaptures` evaluates a tile of pixels plus a halo in threadgroup memory. The
/// kernel's tile and the dispatch's threadgroup size are the same constants.
#define MG_BLEND_TILE_WIDTH 32
#define MG_BLEND_TILE_HEIGHT 8

#endif
