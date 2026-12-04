// The input, with a 24 px block at the top-right corner that shows
// iCursorVisible: green while the cursor is on this chain's window, blue
// while it is not.
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    fragColor = texture(iChannel0, fragCoord / iResolution.xy);
    if (fragCoord.x >= iResolution.x - 24.0 && fragCoord.y < 24.0) {
        fragColor = iCursorVisible != 0 ? vec4(0.0, 1.0, 0.0, 1.0) : vec4(0.0, 0.0, 1.0, 1.0);
    }
}
