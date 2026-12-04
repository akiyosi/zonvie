// iBelowFloats and nothing else: what the chain's window is given as the
// frame under it.
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    fragColor = texture(iBelowFloats, fragCoord / iResolution.xy);
}
