package main

import (
	"os"
	"regexp"
	"strings"
)

var regionName = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9 ._-]{0,47}$`)
var regionalNode = regexp.MustCompile(`(?:^|[.-])((?:us|ap|eu|sa|ca|af|me|il|mx|cn)-(?:gov-)?(?:north|south|east|west|central|northeast|northwest|southeast|southwest)-[1-9][0-9]*)(?:[.-]|$)`)

// Report the serving node, never the ingress location or the client's country.
func relayRegion() string {
	for _, key := range []string{"RELAY_REGION", "AWS_REGION", "AWS_DEFAULT_REGION"} {
		if value := strings.TrimSpace(os.Getenv(key)); regionName.MatchString(value) {
			return value
		}
	}
	// Only expose the AWS region component of a regional node name.
	if match := regionalNode.FindStringSubmatch(os.Getenv("RELAY_NODE_NAME")); match != nil {
		return match[1]
	}
	return ""
}
