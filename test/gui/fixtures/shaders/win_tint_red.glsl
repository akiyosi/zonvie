// The input with its red channel forced to 1: every pixel the chain wrote is
// red-heavy, and what it read is still legible in green and blue.
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    vec4 c = texture(iChannel0, fragCoord / iResolution.xy);
    c.r = 1.0;
    fragColor = c;
}
