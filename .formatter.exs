[
  import_deps: [:phoenix],
  plugins: [Phoenix.LiveView.HTMLFormatter],
  inputs: ["*.{heex,ex,exs}", "{config,lib,test}/**/*.{heex,ex,exs}"],
  export: [
    locals_without_parens: [
      observer_dashboard: 1,
      observer_dashboard: 2,
      observer_api: 1,
      observer_api: 2
    ]
  ],
  locals_without_parens: [
    observer_dashboard: 1,
    observer_dashboard: 2,
    observer_api: 1,
    observer_api: 2
  ]
]
