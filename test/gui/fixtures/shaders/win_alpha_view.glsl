// The input's alpha as a grey level: white where the frame is opaque, black
// where it is clear. Alpha never reaches a capture any other way.
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    float a = texture(iChannel0, fragCoord / iResolution.xy).a;
    fragColor = vec4(a, a, a, 1.0);
}
