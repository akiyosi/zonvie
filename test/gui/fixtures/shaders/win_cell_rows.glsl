// Magenta over every pixel whose cell has a pure green background, the
// input elsewhere. The cell comes from the cell text at the place the cell
// helpers give for the pixel, so green shows wherever the helpers and the
// drawn rows disagree: a row drawn mid-scroll that the helpers still look
// up at rest.
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    fragColor = texture(iChannel0, fragCoord / iResolution.xy);
    ivec2 cell = zonvieCellAt(fragCoord);
    if (cell.x < 0) return;
    vec3 bg = zonvieCellBgAt(cell);
    if (bg.g > 0.9 && bg.r < 0.1 && bg.b < 0.1) fragColor = vec4(1.0, 0.0, 1.0, 1.0);
}
