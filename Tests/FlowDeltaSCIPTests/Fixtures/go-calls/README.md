# Go SCIP call fixture

This fixture indexes a generic call through a package alias with scip-go v0.2.9. Run the following commands from this directory using Go 1.26 or later.

```sh
go install github.com/scip-code/scip-go/cmd/scip-go@v0.2.9
scip-go index --skip-tests --module-version=v0.0.0 --repository-remote=example.com/flowdelta-fixture
```

The index records the generation directory in its metadata. The tests use repository-relative document paths.
