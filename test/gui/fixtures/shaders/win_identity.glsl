// The input, unchanged: a frame drawn through this chain must equal the frame
// drawn without it, pixel for pixel.
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    fragColor = texture(iChannel0, fragCoord / iResolution.xy);
}
