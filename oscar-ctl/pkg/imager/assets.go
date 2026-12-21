package imager

import "embed"

//go:embed templates/*
var embeddedTemplates embed.FS

// EmbeddedTemplateNames lists all canonical CIDATA files synced from dist/release/ubuntu/autoinstall/.
var EmbeddedTemplateNames = []string{
	"user-data.yaml",
	"meta-data",
	"stage-oscar.sh",
	"oscar-unpack-bundle.py",
	"oscar-wizard",
	"oscar-appliance-console.py",
	"oscar-installer-lib.py",
	"oscar-capture-install-failure.sh",
}

// ReadEmbeddedTemplate returns the raw bytes of an embedded CIDATA template file.
func ReadEmbeddedTemplate(name string) ([]byte, error) {
	return embeddedTemplates.ReadFile("templates/" + name)
}
