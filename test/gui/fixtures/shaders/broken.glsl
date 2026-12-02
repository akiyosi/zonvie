// Fails to compile: `undeclared_identifier` is never declared.
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    fragColor = vec4(undeclared_identifier, 0.0, 0.0, 1.0);
}
