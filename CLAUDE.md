# Reparto de modelos (subagentes)

Regla pedida por el usuario solo para este proyecto.

- **Leer archivos, buscar y ejecutar comandos** (ls, git, grep, tests, builds): delegar al subagente `lector` (haiku).
- **Pensar la lógica** (diseño, causa raíz de bugs, trade-offs, decisiones antes de implementar): delegar al subagente `pensador` (opus).
- **Implementar** (escribir/editar código): lo hace la sesión principal, que corre en sonnet. No delegar la implementación.
- Excepción: una lectura o comando trivial de un solo paso, cuando ya se sabe la ruta exacta, se puede hacer directo; delegar cuesta más que hacerlo.
