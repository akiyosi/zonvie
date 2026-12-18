// Two marks only iPrevFrame can carry from one frame to the next.
//
// Upper half: a magenta column 8 px wide at x = 96, and every pixel the
// previous frame had magenta. A previous frame of another size, sampled into
// this one, leaves a second column.
//
// Lower-left 32 px block: a counter in red that rises by a quarter each frame
// it finds its own last value, so it reaches magenta only after four frames
// of this chain's own output; anything else as the previous frame holds it at
// a quarter.
//
// iTime is referenced so frames keep coming while the counter rises.
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    vec2 uv = fragCoord / iResolution.xy;
    vec4 prev = texture(iPrevFrame, uv);
    fragColor = texture(iChannel0, uv);
    if (fragCoord.x < 32.0 && fragCoord.y >= iResolution.y - 32.0) {
        float n = (prev.g < 0.1 && prev.b > 0.9) ? prev.r : 0.0;
        fragColor = vec4(min(n + 0.25, 1.0), 0.0, 1.0, 1.0);
    } else if (fragCoord.y < 0.5 * iResolution.y) {
        bool mark = fragCoord.x >= 96.0 && fragCoord.x < 104.0;
        bool carried = prev.r > 0.9 && prev.g < 0.1 && prev.b > 0.9;
        if (mark || carried) fragColor = vec4(1.0, 0.0, 1.0, 1.0);
    }
    fragColor.rgb += 0.0 * iTime;
}
