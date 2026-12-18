// Takes the cursor and draws none: with this chain on the window that holds
// the cursor, no cursor may appear anywhere.
//
// @zonvie-owns-cursor
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    fragColor = texture(iChannel0, fragCoord / iResolution.xy);
}
