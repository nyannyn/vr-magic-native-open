# Hides personal details in build and upload logs (the repo is public, so anyone can read them).
# Apple prints the developer account's legal name next to the team ID and in the signing certificate's name.
s/\(([^()]+) \((Individual|Company|Organization|Company\/Organization|Enterprise)\)\)/(*** (\2))/g
s/((iPhone|Apple) (Distribution|Development|Developer)[A-Za-z ]*: )[^(]+\(/\1*** (/g
s/(common name|commonName|Common Name|teamName|team_name|Team Name|TEAM_NAME)(["' ]*[=:]["' ]*)[^",;]+/\1\2***/g
s/(Serial Number|serialNumber|Fingerprint|fingerprint)(["' ]*[=:]?["' ]*)[0-9A-Fa-f]{16,}/\1\2***/g
s/[A-Za-z0-9._%+*-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/***@***/g
