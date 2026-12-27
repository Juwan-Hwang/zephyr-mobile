//go:build nosingbox

package main

import "errors"

const hasSingbox = false

var errNoSingbox = errors.New("built with -tags nosingbox")

func singboxVersion() string    { return "" }
func singboxCheck(string) error { return errNoSingbox }
func singboxStart(string) error { return errNoSingbox }
func singboxStop()              {}
