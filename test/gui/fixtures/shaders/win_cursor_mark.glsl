// The input, with pure green over the rectangle iCurrentCursor names:
// (left, bottom, width, height) in this chain's own pixels. The green lands
// on the cursor's cell only when the rect is in the window's space.
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    fragColor = texture(iChannel0, fragCoord / iResolution.xy);
    vec4 c = iCurrentCursor;
    if (fragCoord.x >= c.x && fragCoord.x < c.x + c.z && fragCoord.y >= c.y - c.w && fragCoord.y < c.y) {
        fragColor = vec4(0.0, 1.0, 0.0, 1.0);
    }
}
