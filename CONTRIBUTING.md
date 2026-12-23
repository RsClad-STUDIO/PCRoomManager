# Contributing

Thank you for your interest in contributing to PCRoomManager.

## Before Contributing

- Check existing issues and pull requests to avoid duplicate work.
- For significant changes, open an issue first to discuss the proposal.
- Keep changes focused and avoid unrelated refactoring.

## Development

- Use PowerShell 7 for development unless compatibility with Windows
  PowerShell 5.1 is specifically required.
- Preserve compatibility with Windows PowerShell 5.1 for scripts and
  functionality that are intended to support it.
- Do not commit personal configuration, credentials, signing keys,
  generated packages, or machine-specific data.

## Testing

- Run the relevant local test scripts before submitting a pull request.
- Run the regression tests affected by your changes.
- Include the commands executed and their results in the pull request.
- Do not claim that tests passed unless they were actually executed.

## Pull Requests

Please include:
- A clear description of the change
- The reason for the change
- Relevant test results
- Any compatibility considerations

Keep pull requests focused and update documentation when behavior changes.
