#!/usr/bin/env bash
# Execute the same reliability fixtures on Command Line Tools hosts without XCTest.
set -euo pipefail
repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repository_root"
swift build --product switchgpt
build_directory="$(swift build --show-bin-path)"
check_directory="$(mktemp -d "${TMPDIR:-/tmp}/switchgpt-details-check.XXXXXX")"
trap 'rm -rf "$check_directory"' EXIT
python3 - "$check_directory/check.swift" <<'PY'
from pathlib import Path
import re, sys
suite_names = ['AccountDetailsReliabilityTests', 'BackgroundUsageSnapshotTests', 'BackgroundUsageRefreshTests']
test_directory = Path('Tests/SwitchGPTSafetyCoreTests')
sources = [(test_directory / f'{suite}.swift').read_text() for suite in suite_names]
source = '\n'.join(sources).replace('import XCTest', '')
source += '''
import Foundation
class XCTestCase {}
func XCTAssertEqual<T: Equatable>(_ actual: T, _ expected: T) {
  precondition(actual == expected, "Expected \\(expected), got \\(actual)")
}
func XCTAssertNil(_ value: Any?) { precondition(value == nil, "Expected nil") }
func XCTAssertTrue(_ value: Bool) { precondition(value, "Expected true") }
func XCTAssertFalse(_ value: Bool) { precondition(!value, "Expected false") }
func XCTUnwrap<T>(_ value: T?) throws -> T {
  guard let value else { preconditionFailure("Expected a value") }
  return value
}
func XCTAssertThrowsError<T>(_ expression: @autoclosure () throws -> T, _ check: (Error) -> Void = { _ in }) {
  do {
    _ = try expression()
    preconditionFailure("Expected an error")
  } catch {
    check(error)
  }
}
func XCTFail(_ message: String) { preconditionFailure(message) }
'''
calls = []
number_of_tests = 0
for index, (suite, suite_source) in enumerate(zip(suite_names, sources)):
    methods = re.findall(r'func (test\w+)\(\)( async)?( throws)?\s*\{', suite_source)
    assert len(methods) == len(re.findall(r'func test\w+\(', suite_source)), f'Update runner for {suite}'
    calls.append(f'    let suite{index} = {suite}()')
    for name, is_async, throws in methods:
        prefix = ('try ' if throws else '') + ('await ' if is_async else '')
        calls.extend([f'    {prefix}suite{index}.{name}()', f'    print("PASS: {name}")', '    fflush(nil)'])
    number_of_tests += len(methods)
source += '''
@main struct DetailsRegressionCheck {
  @MainActor static func main() async throws {
''' + '\n'.join(calls) + f'''
    print("PASS: {number_of_tests} account-details and background usage cases (standalone Swift assertions)")
''' + '''
  }
}
'''
Path(sys.argv[1]).write_text(source)
PY
swiftc -parse-as-library -I "$build_directory/Modules" \
  "$check_directory/check.swift" \
  "$build_directory"/SwitchGPTAppCore.build/*.swift.o \
  "$build_directory"/SwitchGPTDesktopIntegration.build/*.swift.o \
  "$build_directory"/SwitchGPTSafetyCore.build/*.swift.o \
  -o "$check_directory/check"
"$check_directory/check"
