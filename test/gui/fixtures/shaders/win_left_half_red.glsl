// Pure red over the left half of iResolution, the input over the right half:
// where the red ends shows which rectangle the chain's coordinates span.
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    if (fragCoord.x / iResolution.x < 0.5) {
        fragColor = vec4(1.0, 0.0, 0.0, 1.0);
    } else {
        fragColor = texture(iChannel0, fragCoord / iResolution.xy);
    }
}
