// A shader that owns its alpha (ZONVIE_SHADER_ALPHA): clear over the left
// half of iResolution, the input over the right half. The alpha it returns
// is kept only by a chain compiled with preserve_alpha; any other chain
// writes an opaque frame.
#define ZONVIE_SHADER_ALPHA 1
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    fragColor = texture(iChannel0, fragCoord / iResolution.xy);
    if (fragCoord.x / iResolution.x < 0.5) fragColor = vec4(0.0);
}
