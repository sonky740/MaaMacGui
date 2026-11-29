@main
struct CheckScreencapWarning {
    static func main() {
        typealias Level = ScreencapWarning.Level
        func check(_ samples: [Int], _ expected: [Level?]) {
            var warning = ScreencapWarning()
            precondition(samples.map { warning.observe(average: $0) } == expected)
        }

        check([419, 1579, 2572, 264, 264, 264, 264, 419, 1579],
              [.slow, .verySlow, nil, nil, nil, .normal, nil, .slow, .verySlow])
        check([399, 400, 799, 800, 399, 399, 400, 399, 399, 399, 800],
              [nil, .slow, nil, .verySlow, nil, nil, nil, nil, nil, .normal, .verySlow])
        check([100, 399, 0, 100, 260], [nil, nil, nil, nil, nil])
        print("Screencap warning thresholds, recovery and recurrence passed")
    }
}
